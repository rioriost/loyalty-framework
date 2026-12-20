use crate::{extract_header, AdjustmentRequest, ApiError};
use axum::{
    extract::{Request, State},
    http::{header::AUTHORIZATION, HeaderValue, Method},
    middleware::Next,
    response::Response,
};
use jsonwebtoken::{decode, Algorithm, DecodingKey, Validation};
use serde::Deserialize;
use std::time::{SystemTime, UNIX_EPOCH};

const ADJUSTMENT_APPROVAL_HEADER: &str = "x-adjustment-approval";
const ADJUSTMENT_APPROVAL_ROLE: &str = "loyalty.adjust.approve";
const MAX_APPROVAL_LIFETIME_SECS: u64 = 300;

#[derive(Clone)]
pub struct ProductionAuth {
    key: DecodingKey,
    validation: Validation,
    stamp_tenant: Option<String>,
}

#[derive(Deserialize)]
struct Claims {
    sub: String,
    tenant_id: String,
    roles: Vec<String>,
}

#[derive(Deserialize)]
struct ApprovalClaims {
    #[serde(flatten)]
    principal: Claims,
    actor_id: String,
    iat: u64,
    exp: u64,
    adjustment: AdjustmentRequest,
}

#[derive(Clone)]
pub(crate) struct VerifiedAdjustmentApproval {
    pub(crate) actor_id: String,
    pub(crate) approver_id: String,
    pub(crate) adjustment: AdjustmentRequest,
}

impl ProductionAuth {
    pub fn new(
        secret: &[u8],
        issuer: &str,
        audience: &str,
        stamp_tenant: Option<String>,
    ) -> anyhow::Result<Self> {
        anyhow::ensure!(
            secret.len() >= 32,
            "LOYALTY_AUTH_HS256_KEY must have at least 32 bytes"
        );
        anyhow::ensure!(
            !issuer.trim().is_empty() && !audience.trim().is_empty(),
            "JWT issuer and audience are required"
        );
        if let Some(tenant) = &stamp_tenant {
            anyhow::ensure!(valid_id(tenant), "Invalid TENANT_ID for DeploymentStamp");
        }
        let mut validation = Validation::new(Algorithm::HS256);
        validation.set_required_spec_claims(&["exp", "iss", "aud", "sub"]);
        validation.set_issuer(&[issuer]);
        validation.set_audience(&[audience]);
        validation.validate_nbf = true;
        validation.leeway = 0;
        Ok(Self {
            key: DecodingKey::from_secret(secret),
            validation,
            stamp_tenant,
        })
    }

    fn verify_adjustment_approval(
        &self,
        request: &Request,
        actor: &Claims,
    ) -> Result<VerifiedAdjustmentApproval, ApiError> {
        let mut values = request.headers().get_all(ADJUSTMENT_APPROVAL_HEADER).iter();
        let token = values
            .next()
            .filter(|_| values.next().is_none())
            .and_then(|value| value.to_str().ok())
            .ok_or(ApiError::SegregationOfDutiesViolation)?;
        let approval = decode::<ApprovalClaims>(token, &self.key, &self.validation)
            .map_err(|_| ApiError::SegregationOfDutiesViolation)?
            .claims;
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| ApiError::SegregationOfDutiesViolation)?
            .as_secs();
        let approver = approval.principal;
        if !valid_id(&approver.sub)
            || approver.sub == actor.sub
            || approver.tenant_id != actor.tenant_id
            || approval.actor_id != actor.sub
            || !approver
                .roles
                .iter()
                .any(|role| role == ADJUSTMENT_APPROVAL_ROLE)
            || !approval
                .exp
                .checked_sub(approval.iat)
                .is_some_and(|lifetime| (1..=MAX_APPROVAL_LIFETIME_SECS).contains(&lifetime))
            || approval.iat > now
            || approval.exp <= now
        {
            return Err(ApiError::SegregationOfDutiesViolation);
        }
        Ok(VerifiedAdjustmentApproval {
            actor_id: actor.sub.clone(),
            approver_id: approver.sub,
            adjustment: approval.adjustment,
        })
    }
}

fn valid_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'@' | b':'))
}

pub(crate) async fn authorize(
    State(auth): State<ProductionAuth>,
    mut request: Request,
    next: Next,
) -> Result<Response, ApiError> {
    let token = request
        .headers()
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.split_once(' '))
        .filter(|(scheme, _)| scheme.eq_ignore_ascii_case("bearer"))
        .map(|(_, token)| token)
        .ok_or(ApiError::Unauthorized)?;
    let claims = decode::<Claims>(token, &auth.key, &auth.validation)
        .map_err(|_| ApiError::Unauthorized)?
        .claims;
    if !valid_id(&claims.tenant_id) || !valid_id(&claims.sub) {
        return Err(ApiError::Unauthorized);
    }
    let tenant_header = extract_header(request.headers(), "X-Tenant-Id");
    if (request.headers().contains_key("X-Tenant-Id") && tenant_header != Some(&claims.tenant_id))
        || auth
            .stamp_tenant
            .as_ref()
            .is_some_and(|tenant| tenant != &claims.tenant_id)
    {
        return Err(ApiError::Forbidden);
    }
    let role = match (request.method(), request.uri().path()) {
        (&Method::POST, "/v1/adjustments") => "loyalty.adjust",
        (&Method::POST, path) if path.starts_with("/v1/reviews/") => "loyalty.review",
        (&Method::GET | &Method::HEAD, _) => "loyalty.read",
        _ => "loyalty.write",
    };
    if !claims.roles.iter().any(|value| value == role) {
        return Err(ApiError::Forbidden);
    }
    if role == "loyalty.adjust" {
        let approval = auth.verify_adjustment_approval(&request, &claims)?;
        request.extensions_mut().insert(approval);
    }
    let headers = request.headers_mut();
    for name in [
        "x-tenant-id",
        "x-isolation-mode",
        "x-debug-tx-time",
        "x-actor-id",
        "x-approver-id",
        "x-actor-role",
        "x-approved-adjustment",
        ADJUSTMENT_APPROVAL_HEADER,
    ] {
        headers.remove(name);
    }
    headers.insert(
        "x-tenant-id",
        HeaderValue::from_str(&claims.tenant_id).map_err(|_| ApiError::Unauthorized)?,
    );
    headers.insert(
        "x-actor-id",
        HeaderValue::from_str(&claims.sub).map_err(|_| ApiError::Unauthorized)?,
    );
    headers.insert(
        "x-isolation-mode",
        HeaderValue::from_static(if auth.stamp_tenant.is_some() {
            "DeploymentStamp"
        } else {
            "SharedRls"
        }),
    );
    Ok(next.run(request).await)
}
