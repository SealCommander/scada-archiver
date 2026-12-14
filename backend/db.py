from contextlib import contextmanager
import psycopg
from psycopg import sql
from psycopg.rows import dict_row
from backend.config import DATABASE_DSN, ALLOWED_ROLES


class DatabaseBusinessError(Exception):
    """Понятная пользователю ошибка, порождённая триггером, процедурой или RBAC СУБД."""


def format_pg_error(exc: psycopg.Error) -> str:
    if isinstance(exc, psycopg.errors.InsufficientPrivilege):
        return (
            "Недостаточно прав доступа (RBAC): текущая роль пользователя "
            "не разрешает выполнение этой операции."
        )
    if isinstance(exc, psycopg.errors.UniqueViolation):
        return "Запись с таким уникальным кодом или серийным номером уже существует в базе данных."
    if isinstance(exc, psycopg.errors.ForeignKeyViolation):
        return "Операция отклонена: на объект ссылаются связанные записи или указан несуществующий справочник."
    if isinstance(exc, psycopg.errors.CheckViolation):
        return "Нарушены физические или логические ограничения полей (проверьте границы уставок и дат)."
    if exc.diag and exc.diag.message_primary:
        return exc.diag.message_primary
    return str(exc)


@contextmanager
def get_db_cursor(role: str | None = None, user_id: int | None = None):
    """
    Открывает транзакцию в PostgreSQL с активацией конкретной роли RBAC
    и пробросом app.current_user_id для сквозного триггера аудита.
    """
    conn = psycopg.connect(DATABASE_DSN, row_factory=dict_row)
    try:
        with conn.cursor() as cur:
            if role:
                if role not in ALLOWED_ROLES:
                    raise DatabaseBusinessError(f"Недопустимая роль СУБД: {role}")
                cur.execute(sql.SQL("SET LOCAL ROLE {}").format(sql.Identifier(role)))
            if user_id is not None:
                cur.execute("SELECT set_config('app.current_user_id', %s, true)", (str(user_id),))
            yield cur
        conn.commit()
    except DatabaseBusinessError:
        conn.rollback()
        raise
    except psycopg.Error as exc:
        conn.rollback()
        raise DatabaseBusinessError(format_pg_error(exc)) from exc
    finally:
        conn.close()