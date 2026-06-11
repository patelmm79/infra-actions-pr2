# Universal Reusable Module Patterns

> Applied across Terraform, Python packages, Node modules, and general libraries

**Core insight:** The patterns from gcp-postgres-terraform & gcp-dbt-terraform aren't Terraform-specific. They're universal patterns for building reusable, maintainable infrastructure and libraries.

---

## Pattern 1: Canonical Repository Structure

**Terraform:**
```
module/
├── terraform/          # Implementation
├── examples/           # Usage patterns
├── docs/               # Operational docs
├── README.md           # User guide
└── CHANGELOG.md        # Version history
```

**Python Package:**
```
package/
├── src/package/        # Implementation
├── examples/           # Usage patterns
├── docs/               # API docs
├── README.md           # User guide
└── CHANGELOG.md        # Version history
```

**Node Module:**
```
module/
├── src/                # Implementation
├── examples/           # Usage patterns
├── docs/               # API docs
├── README.md           # User guide
└── CHANGELOG.md        # Version history
```

**Generic Library:**
```
library/
├── src/                # Implementation
├── examples/           # Usage patterns
├── docs/               # Design docs
├── README.md           # User guide
└── CHANGELOG.md        # Version history
```

**Universal Rule:** Separate implementation from examples from documentation. Each has different audiences.

---

## Pattern 2: Contract-Driven Design

### For Any Module/Library

1. **Input Contract** (What consumers pass in)
   - Clearly document all inputs
   - Add validation/constraints
   - Provide defaults where safe

2. **Implementation** (The actual logic)
   - Pure business logic
   - No hardcoded consumer-specific values
   - No magic strings

3. **Output Contract** (What consumers get back)
   - Document all outputs
   - Explain what each output means
   - Think about what downstream users need

**Python example:**
```python
def create_database_connection(
    host: str,                          # Required input
    port: int = 5432,                   # Optional with default
    ssl_enabled: bool = True,           # Optional with default
    connection_timeout: int = 10        # Optional with default
) -> DatabaseConnection:
    """
    Create a database connection.
    
    Args:
        host: Database server hostname (required)
        port: Database port (default: 5432)
        ssl_enabled: Use SSL (default: True)
        connection_timeout: Timeout in seconds (default: 10)
    
    Returns:
        DatabaseConnection: Active connection object
        
    Raises:
        ConnectionError: If connection fails
        ValidationError: If inputs invalid
    """
    # Validate inputs
    if not isinstance(port, int) or port < 1 or port > 65535:
        raise ValidationError(f"Port must be 1-65535, got {port}")
    
    # Implementation
    conn = DatabaseConnection(host, port, ssl_enabled, connection_timeout)
    return conn
```

**TypeScript example:**
```typescript
interface DatabaseConfig {
  host: string;           // Required
  port?: number;          // Optional, defaults to 5432
  sslEnabled?: boolean;   // Optional, defaults to true
  timeout?: number;       // Optional, defaults to 10000
}

interface DatabaseConnection {
  execute(query: string): Promise<Result>;
  close(): Promise<void>;
}

export function createConnection(config: DatabaseConfig): DatabaseConnection {
  // Validate
  if (!config.host) throw new Error("host is required");
  if (config.port && (config.port < 1 || config.port > 65535)) {
    throw new Error("port must be 1-65535");
  }
  
  // Implement
  return new DatabaseConnection(config);
}
```

---

## Pattern 3: Environment Separation

**Terraform:** Different tfvars files
```bash
terraform plan -var-file=dev.tfvars
terraform plan -var-file=prod.tfvars
```

**Python:** Config objects or environment files
```python
from dataclasses import dataclass
from typing import Literal

@dataclass
class Config:
    environment: Literal["dev", "staging", "prod"]
    database_url: str
    log_level: str
    max_connections: int

# Load from .env files
dev_config = Config(
    environment="dev",
    database_url=os.getenv("DB_URL_DEV"),
    log_level="DEBUG",
    max_connections=10
)

prod_config = Config(
    environment="prod",
    database_url=os.getenv("DB_URL_PROD"),
    log_level="WARNING",
    max_connections=100
)
```

**Node:** Environment-specific config modules
```javascript
// config/dev.js
module.exports = {
  environment: "dev",
  databaseUrl: process.env.DB_URL_DEV,
  logLevel: "debug",
  maxConnections: 10
};

// config/prod.js
module.exports = {
  environment: "prod",
  databaseUrl: process.env.DB_URL_PROD,
  logLevel: "warning",
  maxConnections: 100
};

// config/index.js
const env = process.env.NODE_ENV || "dev";
module.exports = require(`./${env}.js`);
```

**Universal Rule:** Environment differences go in config files, not code branches.

---

## Pattern 4: Semantic Versioning with Tag Discipline

**For All Languages/Frameworks:**

```
v1.27.0   ← Current production
v1.10.0   ← Feature: new API endpoint
v1.6.1    ← Bugfix: connection pooling
v2.0.0    ← Breaking: new API structure
```

**Package manager pinning:**

Python:
```
# requirements.txt
postgresql-adapter==1.27.0  # Pin to exact version
```

Node:
```json
{
  "dependencies": {
    "postgresql-adapter": "1.27.0"
  }
}
```

Go:
```go
require github.com/darojaai/postgresql-adapter v1.27.0
```

**Rule:** Always pin to specific versions, not ranges or branches.

---

## Pattern 5: Documentation-First Development

**Every module should have:**

1. **README.md**
   - What this module does
   - Quick start (5 min to first success)
   - Feature list
   - Architecture diagram (if complex)

2. **CHANGELOG.md**
   - Version history
   - What changed in each version
   - Migration notes for breaking changes

3. **examples/**
   - Minimal working example
   - Real-world example (integration with other modules)

4. **docs/**
   - API reference (auto-generated is best)
   - Design decisions (why this way?)
   - Troubleshooting guide

**Example: Python package**
```
src/my_package/
├── __init__.py
├── main.py
└── utils.py

docs/
├── API.md              # Auto-generated from docstrings
├── ARCHITECTURE.md     # Design decisions
└── TROUBLESHOOTING.md  # Common issues

examples/
├── basic.py            # Minimal usage
└── with_other_libs.py  # Integration example

README.md               # User guide
CHANGELOG.md            # Version history
```

---

## Pattern 6: Module Composition

**Terraform:**
```hcl
module "database" {
  source = "github.com/org/postgres-module?ref=v1.27"
  host = "10.0.0.2"
  # ...
}

module "app" {
  source = "github.com/org/app-module?ref=v1.10"
  database_host = module.database.internal_ip
  # ...
}
```

**Python:**
```python
from postgres_adapter import PostgresConnection
from app_service import AppService

db = PostgresConnection(host="localhost", port=5432)
app = AppService(database=db)
```

**Node:**
```javascript
const PostgresAdapter = require("postgres-adapter");
const AppService = require("app-service");

const db = new PostgresAdapter({ host: "localhost", port: 5432 });
const app = new AppService({ database: db });
```

**Rule:** Design modules to be composable. Outputs from one module become inputs to another.

---

## Pattern 7: Validation & Testing

**Universal Pattern:**

1. **Input validation** (fail fast, fail loud)
2. **Contract tests** (outputs match promises)
3. **Integration tests** (module works with real dependencies)
4. **Example validation** (examples actually run)

**Python example:**
```python
import pytest

def test_connection_validation():
    """Input validation catches bad ports."""
    with pytest.raises(ValidationError):
        create_connection(host="localhost", port=99999)

def test_connection_output_contract():
    """Output has all promised methods."""
    conn = create_connection(host="localhost")
    assert hasattr(conn, "execute")
    assert hasattr(conn, "close")
    assert callable(conn.execute)

def test_integration_with_real_postgres():
    """Actually connects to test database."""
    conn = create_connection(host=os.getenv("TEST_DB_HOST"))
    result = conn.execute("SELECT 1")
    assert result is not None
```

**TypeScript example:**
```typescript
describe("DatabaseConnection", () => {
  test("validates port range", () => {
    expect(() => createConnection({ host: "localhost", port: 99999 }))
      .toThrow("port must be 1-65535");
  });

  test("output has all required methods", () => {
    const conn = createConnection({ host: "localhost" });
    expect(conn).toHaveProperty("execute");
    expect(conn).toHaveProperty("close");
  });

  test("integration with real database", async () => {
    const conn = createConnection({ host: process.env.TEST_DB_HOST });
    const result = await conn.execute("SELECT 1");
    expect(result).toBeDefined();
  });
});
```

---

## Pattern 8: Secret Management

**Universal Rule:** Never hardcode secrets. Externalize them.

**Terraform:**
```hcl
variable "database_password" {
  type      = string
  sensitive = true
}
```

**Python:**
```python
import os
from dotenv import load_dotenv

load_dotenv()  # Load from .env file (not checked in)

password = os.getenv("DATABASE_PASSWORD")
if not password:
    raise ValueError("DATABASE_PASSWORD environment variable not set")
```

**Node:**
```javascript
require("dotenv").config();

const password = process.env.DATABASE_PASSWORD;
if (!password) {
  throw new Error("DATABASE_PASSWORD environment variable not set");
}
```

**Principle:** Use environment variables, Secret Manager (GCP), Vault, or similar. Never embed secrets in code or config files.

---

## Pattern 9: Agentic Workflows (Universal)

### Validation Agent
**For any module type:**
```
1. Check input contracts documented
2. Check output contracts documented
3. Validate example runs successfully
4. Check no hardcoded values
5. Check CHANGELOG updated
```

### Migration Agent
**For version bumps:**
```
1. Parse CHANGELOG for breaking changes
2. Compare old API to new API
3. Generate migration guide
4. Test migration on examples
```

### Health Monitoring Agent
**For deployed modules:**
```
1. Check for newer versions
2. Security advisories
3. Integration compatibility
4. Usage metrics (if available)
```

### Dependency Audit Agent
**For all languages:**
```
1. Find outdated dependencies
2. Check for security vulnerabilities
3. Alert on breaking changes in transitive deps
4. Suggest update strategy
```

---

## Pattern 10: CI/CD for Modules (Not Just Apps)

**Universal workflow:**

```yaml
on:
  push:
    branches: [main]

jobs:
  validate:
    - Lint code
    - Format check
    - Type check (if applicable)
    - Security scan

  test:
    - Unit tests
    - Integration tests
    - Example validation

  version:
    - Bump version in version file
    - Update CHANGELOG
    - Create git tag
    - Create GitHub release

  publish:
    - Publish to package manager (PyPI, npm, etc.)
    - Document version in registry
```

**Key:** Tag and release the module as a versioned artifact, not just a branch.

---

## Application Matrix

| Pattern | Terraform | Python | Node | Go | Java | Notes |
|---------|-----------|--------|------|----|----|-------|
| Canonical Structure | ✅ | ✅ | ✅ | ✅ | ✅ | Universal |
| Contract Design | ✅ | ✅ | ✅ | ✅ | ✅ | Core principle |
| Environment Config | ✅ | ✅ | ✅ | ✅ | ✅ | Separate from code |
| Semantic Versioning | ✅ | ✅ | ✅ | ✅ | ✅ | Tag-based |
| Documentation-First | ✅ | ✅ | ✅ | ✅ | ✅ | API contracts |
| Module Composition | ✅ | ✅ | ✅ | ✅ | ✅ | Outputs→Inputs |
| Validation & Testing | ✅ | ✅ | ✅ | ✅ | ✅ | Prevent integration bugs |
| Secret Management | ✅ | ✅ | ✅ | ✅ | ✅ | Never hardcode |
| Agentic Workflows | ✅ | ✅ | ✅ | ✅ | ✅ | Runtime-agnostic |
| Module CI/CD | ✅ | ✅ | ✅ | ✅ | ✅ | Release discipline |

**Conclusion:** These patterns are language/framework-agnostic. They apply to building any reusable module.

---

## Next Steps

### Immediate (This Week)
1. **Module Creation Skill** — Scaffold Python, Node, and Terraform modules
2. **Validation Workflow** — GitHub Actions workflow for all module types
3. **Documentation Generator** — Auto-generate docs from code

### Short Term (This Month)
1. **Module Catalog** — Registry of all DarojaAI modules across languages
2. **Upgrade Assistant** — Help consumers upgrade across versions
3. **Dependency Audit** — Monitor all modules for security updates

### Medium Term (Quarter)
1. **Template Repository** — Git template repos for each language
2. **Shared Testing Framework** — Common test patterns across languages
3. **Version Compatibility Matrix** — Which versions work together

---

**Key Insight:** Building reusable, composable modules is a *discipline*, not a language feature. These patterns apply everywhere.

**Last Updated:** 2026-05-01
