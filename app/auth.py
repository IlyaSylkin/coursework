import hashlib
import hmac
import secrets
from datetime import datetime, timedelta, timezone

import jwt


ISSUER = "coursework-tickets"


def password_hash(password: str) -> str:
    salt = secrets.token_bytes(16)
    derived = hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1)
    return f"{salt.hex()}:{derived.hex()}"


def password_matches(password: str, stored: str) -> bool:
    salt, expected = stored.split(":", maxsplit=1)
    actual = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), n=16384, r=8, p=1)
    return hmac.compare_digest(actual, bytes.fromhex(expected))


def issue_token(user_id: int, secret: str) -> str:
    now = datetime.now(timezone.utc)
    return jwt.encode(
        {"sub": str(user_id), "iss": ISSUER, "iat": now, "exp": now + timedelta(hours=2)},
        secret,
        algorithm="HS256",
    )


def token_user(token: str, secret: str) -> int:
    claims = jwt.decode(
        token,
        secret,
        algorithms=["HS256"],
        issuer=ISSUER,
        options={"require": ["sub", "iss", "iat", "exp"]},
    )
    return int(claims["sub"])
