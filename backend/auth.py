from fastapi import Request, HTTPException, status
from itsdangerous import URLSafeSerializer, BadSignature
from backend.config import SECRET_KEY

serializer = URLSafeSerializer(SECRET_KEY, salt="scada-session")
COOKIE_NAME = "scada_auth"

ROLE_LABELS = {
    "role_operator": "Оператор стенда",
    "role_metrologist": "Метролог / Инженер оборудования",
    "role_analyst": "Исследователь / Аналитик",
}


def encode_user_session(user: dict) -> str:
    return serializer.dumps(
        {
            "user_id": user["user_id"],
            "username": user["username"],
            "full_name": user["full_name"],
            "role": user["role"],
            "role_label": ROLE_LABELS.get(user["role"], user["role"]),
        }
    )


def get_current_user(request: Request) -> dict | None:
    token = request.cookies.get(COOKIE_NAME)
    if not token:
        return None
    try:
        return serializer.loads(token)
    except BadSignature:
        return None


def require_user(request: Request) -> dict:
    user = get_current_user(request)
    if not user:
        raise HTTPException(status_code=status.HTTP_303_SEE_OTHER, headers={"Location": "/login"})
    return user
