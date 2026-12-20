FROM python:3.13-alpine
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /app
COPY tests/staging-receiver/requirements.txt ./
RUN apk upgrade --no-cache \
    && pip install --no-cache-dir -r requirements.txt \
    && pip check \
    && pip uninstall -y setuptools pip \
    && rm -rf /usr/local/lib/python3.13/ensurepip
COPY --chown=10001:10001 tests/staging-receiver/receiver.py tests/staging-receiver/receipt_contract.py ./
USER 10001:10001
EXPOSE 8080
ARG RELEASE_SOURCE_SHA
LABEL org.opencontainers.image.revision="${RELEASE_SOURCE_SHA}"
CMD ["python", "receiver.py"]
