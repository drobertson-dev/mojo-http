# Adapted from mojo-http 602712239059a22ec33e6c88c985617f13047948 (mojo_http/api/__init__.mojo).
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""A FastAPI-shaped layer on mojo_http: endpoints as structs whose fields
are their inputs, JSON and validation by compile-time reflection, and an
OpenAPI document with Swagger UI. See `api.mojo`."""

from http_app import Request, Response, serve

from .api import (
    Api,
    ApiRouter,
    AsyncRoute,
    AsyncDependency,
    Inputs,
    Resolver,
    AsyncResolver,
    Cleanup,
    AsyncCleanup,
    Ending,
    CleanupContext,
    Body,
    Cookie,
    Form,
    File,
    UploadFile,
    Dependency,
    Depends,
    Security,
    SecurityScheme,
    SecurityScopes,
    HTTPException,
    Header,
    Input,
    NoState,
    Path,
    Query,
    Route,
    State,
)
from .json import from_json, to_json
from .output import Flatten, encode_bytes, send_json
from .types import Date, DateTime, UUID

from .rules import (
    NO_PATTERN,
    Checked,
    Choice,
    Enum,
    Field,
    IntChoice,
    IntEnum,
    IntOneOf,
    Map,
    OneOf,
)

from .security import (
    Scope,
    HTTPAuthorizationCredentials,
    HTTPBasicCredentials,
    OAuth2AuthorizationCodeBearer,
    OpenIdConnect,
    OAuth2PasswordBearer,
    HTTPBearer,
    HTTPBasic,
    APIKeyHeader,
    APIKeyQuery,
    APIKeyCookie,
    OAuth2PasswordRequestForm,
    OAuth2PasswordRequestFormStrict,
)
