"""A FastAPI-shaped layer on mojo_http: endpoints as structs whose fields
are their inputs, JSON and validation by compile-time reflection, and an
OpenAPI document with Swagger UI. See `api.mojo`."""

from mojo_http.http import AsyncMiddleware, Middleware, Next, Request, Response, ResponseInfo, serve, serve_tls

from .cleanup import AsyncCleanup, Cleanup, CleanupContext, Ending
from .api import (
    Api,
    ApiRouter,
    AsyncDependency,
    AsyncResolver,
    AsyncRoute,
    Body,
    Checked,
    Choice,
    Cookie,
    Dependency,
    Depends,
    Enum,
    Field,
    File,
    Form,
    HTTPException,
    Header,
    Input,
    Inputs,
    IntChoice,
    IntEnum,
    IntOneOf,
    Map,
    NoState,
    OneOf,
    Path,
    Query,
    Resolver,
    Route,
    Security,
    SecurityScheme,
    SecurityScopes,
    State,
    UploadFile,
)
from .document import JsonDocument
from .multipart import FormData, read_form
from .json import Flatten, JsonWritable, RawJson, encode_as, encode_bytes, encode_fields_bytes, from_json, send_json, send_json_as, to_json
from .security import (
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
    Scope,
    ScopeDecl,
)
from .types import Date, DateTime, Time, TimeDelta, UUID
