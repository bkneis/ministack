# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Is

MiniStack is a free, open-source AWS emulator that emulates 40+ AWS services on a single port (4566). It is a drop-in LocalStack replacement. Unlike LocalStack, it uses real infrastructure for some services — actual Docker containers for ECS/Lambda, real Redis for ElastiCache, real PostgreSQL/MySQL for RDS, real DuckDB for Athena.

## Commands

### Running

```bash
make run           # docker build + start container
make run-compose   # start with docker-compose (includes Redis)
make stop          # stop container
make health        # curl health check endpoint
make logs          # tail container logs
```

Start MiniStack directly (for development):
```bash
REDIS_HOST=localhost python -m hypercorn ministack.app:app --bind 0.0.0.0:4566 --keep-alive 75
```

### Testing

```bash
# Full test suite (mirrors CI)
pytest tests/ -v -n 3 --dist=loadfile -m "not serial"   # parallel phase
pytest tests/ -v --tb=short -m "serial"                  # serial phase

# Single test file
pytest tests/test_s3.py -v

# Single test
pytest tests/test_s3.py::test_s3_create_bucket -v

# By keyword
pytest tests/ -k "bucket" -v
```

Tests require MiniStack to be running and these packages installed:
```bash
pip install -e ".[dev]"
```

### Linting

```bash
ruff check ministack/
ruff format ministack/
```

## Architecture

### Request Flow

```
HTTP request → app.py (parse Auth/Host/Target) → router.py (SERVICE_PATTERNS) → lazy-loaded service module → response
```

`app.py` is the ASGI entry point. It extracts the account ID from the 12-digit AWS Access Key (multi-tenancy), decodes chunked bodies, and dispatches to service handlers. `router.py` matches services via host patterns (e.g. `s3.amazonaws.com`), `X-Amz-Target` prefixes (e.g. `DynamoDB_`), path prefixes, and query `Action` params.

### Service Modules (`ministack/services/`)

Each AWS service is a single self-contained file. Every service module **must** export:

```python
async def handle_request(method, path, headers, body, query_params) -> tuple[int, dict, bytes]:
    ...

def get_state() -> dict: ...        # snapshot for live persistence
def restore_state(data): ...        # restore from snapshot
def load_persisted_state(data): ... # load from disk on startup
def reset(): ...                    # clear all module-level state
```

Services are lazily imported on first request (saves ~20MB startup RAM). State is stored at module level and namespaced by account via `AccountScopedDict`.

- **JSON services** (DynamoDB, Lambda, SecretsManager, Cognito, …): route by `X-Amz-Target`, return `json_response()`
- **XML services** (S3, SQS, SNS, IAM, RDS, EC2, …): route by `Action` query param or URL path, return XML
- **REST services** (Lambda management, ECS, Route53): route by URL path pattern

### Core Utilities (`ministack/core/`)

| File | Purpose |
|------|---------|
| `router.py` | `SERVICE_PATTERNS` — 40+ patterns mapping requests to service names |
| `responses.py` | `json_response()`, `error_response_json/xml()`, `AccountScopedDict` |
| `lambda_runtime.py` | Lambda execution via subprocess isolation |
| `persistence.py` | State save/restore hooks |
| `hypercorn_compat.py` | Patch for `Expect: 100-continue` (see issue #389) |

### Multi-Tenancy

The AWS Access Key ID doubles as account ID. A 12-digit key is parsed directly as the account ID. Context variables `_request_account_id` and `_request_region` are set per-request via `set_request_account_id()` / `set_request_region()` in `responses.py`. `AccountScopedDict` auto-namespaces all resource dicts by account — use it for any resource collection in a service.

### Tests (`tests/`)

`conftest.py` provides boto3 client fixtures for every service pointing at `MINISTACK_ENDPOINT` (default `localhost:4566`). Credentials are always `test`/`test`. Tests marked `@pytest.mark.serial` mutate global server state and must run in isolation — the CI serial phase handles these after the parallel phase.

## Adding a Service

See `CONTRIBUTING.md` for the full checklist. The four-step pattern:

1. Create `ministack/services/<service>.py` with `handle_request()`, `get_state()`, `restore_state()`, `load_persisted_state()`, `reset()`
2. Register in `app.py` `SERVICE_REGISTRY`
3. Add routing patterns to `router.py` `SERVICE_PATTERNS`
4. Add a boto3 fixture in `tests/conftest.py` and write tests in `tests/test_<service>.py`
