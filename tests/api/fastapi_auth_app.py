"""The auth suite's reference (tests/api/api_check.py --suite auth): FastAPI's
security schemes, the token form, scopes and the OpenAPI security they
produce. tests/api/auth_server.mojo is the same API written with
mojo_http.api; fastapi_auth_expected.json is this one's answers.

    uv run --with fastapi==0.162.0 --with python-multipart==0.0.33 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_auth_app:app --port 8001
"""

from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException, Security
from fastapi.security import (
    APIKeyCookie,
    APIKeyHeader,
    APIKeyQuery,
    HTTPAuthorizationCredentials,
    HTTPBasic,
    HTTPBasicCredentials,
    HTTPBearer,
    OAuth2AuthorizationCodeBearer,
    OAuth2PasswordBearer,
    OAuth2PasswordRequestForm,
    OAuth2PasswordRequestFormStrict,
    OpenIdConnect,
    SecurityScopes,
)
from pydantic import BaseModel

app = FastAPI(title="Auth")

oauth2 = OAuth2PasswordBearer(tokenUrl="token", scopes={"items": "Read items", "me": "Read me"})
maybe_oauth2 = OAuth2PasswordBearer(tokenUrl="token", scheme_name="MaybeOAuth2", auto_error=False)
bearer = HTTPBearer()
maybe_bearer = HTTPBearer(scheme_name="MaybeBearer", auto_error=False)
basic = HTTPBasic(realm="api")
maybe_basic = HTTPBasic(scheme_name="MaybeBasic", auto_error=False)
key_header = APIKeyHeader(name="X-Key")
key_query = APIKeyQuery(name="key", auto_error=False)
key_cookie = APIKeyCookie(name="session")
code = OAuth2AuthorizationCodeBearer(
    authorizationUrl="https://auth.example/authorize",
    tokenUrl="https://auth.example/token",
    refreshUrl="https://auth.example/refresh",
    scopes={"read": "Read things"},
    scheme_name="Code",
)
maybe_code = OAuth2AuthorizationCodeBearer(
    authorizationUrl="/authorize", tokenUrl="/token", scheme_name="MaybeCode", auto_error=False
)
oidc = OpenIdConnect(openIdConnectUrl="https://auth.example/.well-known/openid-configuration")
maybe_oidc = OpenIdConnect(openIdConnectUrl="/openid", scheme_name="MaybeOidc", auto_error=False)


class Token(BaseModel):
    access_token: str
    token_type: str
    scopes: list[str]
    grant_type: str | None = None


class Strict(BaseModel):
    username: str
    grant_type: str


class Bearer(BaseModel):
    token: str


class Maybe(BaseModel):
    token: str | None = None


class Credentials(BaseModel):
    scheme: str
    credentials: str


class Basic(BaseModel):
    username: str
    password: str


class Keys(BaseModel):
    header: str
    query: str | None = None


class Session(BaseModel):
    session: str


class Me(BaseModel):
    name: str
    scopes: list[str]


class Done(BaseModel):
    ok: bool


def current_user(scopes: SecurityScopes, token: Annotated[str, Depends(oauth2)]) -> Me:
    if token != "good":
        raise HTTPException(401, "Invalid token", headers={"WWW-Authenticate": f'Bearer scope="{scopes.scope_str}"'})
    return Me(name="ana", scopes=scopes.scopes)


@app.post("/token")
def log_in(form: Annotated[OAuth2PasswordRequestForm, Depends()]) -> Token:
    return Token(access_token=form.username, token_type="bearer", scopes=form.scopes, grant_type=form.grant_type)


@app.post("/token/strict")
def log_in_strictly(form: Annotated[OAuth2PasswordRequestFormStrict, Depends()]) -> Strict:
    return Strict(username=form.username, grant_type=form.grant_type)


@app.get("/oauth")
def read_oauth(token: Annotated[str, Depends(oauth2)]) -> Bearer:
    return Bearer(token=token)


@app.get("/oauth/maybe")
def read_maybe_oauth(token: Annotated[str | None, Depends(maybe_oauth2)]) -> Maybe:
    return Maybe(token=token)


@app.get("/code")
def read_code(token: Annotated[str, Depends(code)]) -> Bearer:
    return Bearer(token=token)


@app.get("/code/maybe")
def read_maybe_code(token: Annotated[str | None, Depends(maybe_code)]) -> Maybe:
    return Maybe(token=token)


@app.get("/oidc")
def read_oidc(token: Annotated[str, Depends(oidc)]) -> Bearer:
    return Bearer(token=token)


@app.get("/oidc/maybe")
def read_maybe_oidc(token: Annotated[str | None, Depends(maybe_oidc)]) -> Maybe:
    return Maybe(token=token)


@app.get("/bearer")
def read_bearer(c: Annotated[HTTPAuthorizationCredentials, Depends(bearer)]) -> Credentials:
    return Credentials(scheme=c.scheme, credentials=c.credentials)


@app.get("/bearer/maybe")
def read_maybe_bearer(c: Annotated[HTTPAuthorizationCredentials | None, Depends(maybe_bearer)]) -> Maybe:
    return Maybe(token=c.credentials if c else None)


@app.get("/basic")
def read_basic(c: Annotated[HTTPBasicCredentials, Depends(basic)]) -> Basic:
    return Basic(username=c.username, password=c.password)


@app.get("/basic/maybe")
def read_maybe_basic(c: Annotated[HTTPBasicCredentials | None, Depends(maybe_basic)]) -> Maybe:
    return Maybe(token=c.username if c else None)


@app.get("/keys")
def read_keys(header: Annotated[str, Depends(key_header)], query: Annotated[str | None, Depends(key_query)]) -> Keys:
    return Keys(header=header, query=query)


@app.get("/session")
def read_session(session: Annotated[str, Depends(key_cookie)]) -> Session:
    return Session(session=session)


@app.get("/items")
def read_items(user: Annotated[Me, Security(current_user, scopes=["items"])]) -> Me:
    return user


@app.get("/me", dependencies=[Security(current_user, scopes=["me"])])
def read_me() -> Done:
    return Done(ok=True)


@app.get("/both")
def read_both(token: Annotated[str, Depends(oauth2)], key: Annotated[str, Depends(key_header)]) -> Keys:
    return Keys(header=key, query=token)
