"""Create local Compose secrets once without overwriting an existing .env."""
import secrets
from pathlib import Path

root = Path(__file__).resolve().parents[1]
with (root / ".env").open("x", encoding="utf-8") as config:
    config.write("APP_ORIGIN=http://localhost:8000\n")
    config.write("POSTGRES_PASSWORD=" + secrets.token_hex(32) + "\n")
    config.write("APP_DB_PASSWORD=" + secrets.token_hex(32) + "\n")
    config.write("GITHUB_CREDENTIALS_KEY=" + secrets.token_hex(32) + "\n")
print("Created .env")
