use crate::{extract_header, AdjustmentRequest, ApiError};
use axum::{
    extract::{Request, State},
    http::{header::AUTHORIZATION, HeaderValue, Method},
    middleware::Next,
    response::Response,
};
use jsonwebtoken::{decode, Algorithm, DecodingKey, Validation};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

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
    approval: Option<Approval>,
}

#[derive(Deserialize)]
struct Approval {
    approver_id: String,
    adjustment: AdjustmentRequest,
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
}

fn valid_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'@' | b':'))
}

pub(crate) fn adjustment_digest(request: &AdjustmentRequest) -> Result<String, ApiError> {
    #[derive(Serialize)]
    struct SignedAdjustment<'a> {
        wallet_id: &'a str,
        tx_id: &'a str,
        lot_id: &'a str,
        delta_points: i64,
        expires_epoch: i64,
        reason: &'a str,
    }
    let bytes = serde_json::to_vec(&SignedAdjustment {
        wallet_id: &request.wallet_id,
        tx_id: &request.tx_id,
        lot_id: &request.lot_id,
        delta_points: request.delta_points,
        expires_epoch: request.expires_epoch,
        reason: &request.reason,
    })
    .map_err(|_| ApiError::BadRequest("Could not encode adjustment".into()))?;
    Ok(crate::hex_encode(&Sha256::digest(bytes)))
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
    let headers = request.headers_mut();
    for name in [
        "x-tenant-id",
        "x-isolation-mode",
        "x-debug-tx-time",
        "x-actor-id",
        "x-approver-id",
        "x-actor-role",
        "x-approved-adjustment",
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
    if role == "loyalty.adjust" {
        let approval = claims
            .approval
            .filter(|approval| {
                valid_id(&approval.approver_id) && approval.approver_id != claims.sub
            })
            .ok_or(ApiError::SegregationOfDutiesViolation)?;
        headers.insert(
            "x-approver-id",
            HeaderValue::from_str(&approval.approver_id).map_err(|_| ApiError::Unauthorized)?,
        );
        headers.insert(
            "x-approved-adjustment",
            HeaderValue::from_str(&adjustment_digest(&approval.adjustment)?)
                .map_err(|_| ApiError::Forbidden)?,
        );
    }
    Ok(next.run(request).await)
}
