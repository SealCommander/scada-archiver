import os

DATABASE_DSN = os.getenv(
    "DATABASE_DSN",
    "postgresql://scada_admin:scada_secret_password@localhost:5432/scada_archiver",
)
SECRET_KEY = os.getenv("SECRET_KEY", "scada-archiver-dubna-2026-secret-key")
ALLOWED_ROLES = {"role_operator", "role_metrologist", "role_analyst"}