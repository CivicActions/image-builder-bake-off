# Small bake-off image: Python API with OS build deps and compiled wheels (~8 layers).
# BASE_PREFIX selects the registry for Docker Hub base images (CI uses mirror.gcr.io).
ARG BASE_PREFIX=mirror.gcr.io/library
FROM ${BASE_PREFIX}/python:3.12-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential libpq-dev curl \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install -r requirements.txt
RUN useradd --create-home --uid 10001 app
COPY --chown=10001:10001 app/ ./app/
USER 10001
EXPOSE 8000
CMD ["gunicorn", "app.main:app", "-k", "uvicorn.workers.UvicornWorker", "-b", "0.0.0.0:8000"]
