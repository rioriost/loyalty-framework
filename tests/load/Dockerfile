FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS k6
ENV GOTOOLCHAIN=local CGO_ENABLED=0
WORKDIR /build/k6
RUN k6_module=go.k6.io/k6/v2@v2.4.0 \
    && go mod download "$k6_module" \
    && cp -R "$(go env GOMODCACHE)/${k6_module}/." . \
    && chmod u+w go.mod go.sum \
    && go get golang.org/x/net@v0.64.0 \
    && go build -mod=readonly -trimpath -buildvcs=false -ldflags="-s -w" -o /usr/bin/k6 .

FROM python:3.13-alpine
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PATH="/opt/verification/bin:${PATH}"
RUN apk upgrade --no-cache \
    && apk add --no-cache postgresql17-client ca-certificates \
    && /usr/local/bin/python -m pip uninstall -y setuptools \
    && python3 -m venv /opt/verification \
    && pip install --no-cache-dir azure-data-tables==12.7.0 azure-identity==1.25.1 'psycopg[binary]==3.2.9' \
       msgpack==1.2.4 urllib3==2.8.1 \
    && pip check \
    && pip uninstall -y setuptools pip \
    && /usr/local/bin/python -m pip uninstall -y pip \
    && rm -rf /usr/local/lib/python3.13/ensurepip
COPY --from=k6 /usr/bin/k6 /usr/local/bin/k6
WORKDIR /verification
COPY --chown=10001:10001 tests/staging-receiver/receipt_contract.py ./
COPY --chown=10001:10001 tests/load/run_staging.py tests/load/verify_staging.py tests/load/verify_outbox_slo.sql \
     tests/load/formal_load.json tests/load/k6_stamp_300tps.js tests/load/k6_hot_wallet_20x.js tests/load/ledger_http.js ./
RUN mkdir evidence && chown 10001:10001 evidence
USER 10001:10001
RUN k6 version \
    && python -c 'from psycopg.conninfo import conninfo_to_dict; conninfo_to_dict("dbname=postgres")'
ARG RELEASE_SOURCE_SHA
LABEL org.opencontainers.image.revision="${RELEASE_SOURCE_SHA}"
ENTRYPOINT ["python", "/verification/run_staging.py"]
CMD ["verify"]
