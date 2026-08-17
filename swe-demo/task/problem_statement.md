# Authorization header credentials keep surrounding whitespace

**Repository:** fastapi/fastapi

## Description

When a client sends an `Authorization` header that contains extra whitespace
around the credentials, FastAPI's security dependencies hand the raw, unstripped
value to the application. The extra spaces end up inside the credentials string.

Some proxies and hand-written clients emit a double space after the scheme, or a
trailing space before the newline, and those requests then fail authentication
against tokens that are otherwise valid.

## How to reproduce

```python
from fastapi import FastAPI, Depends
from fastapi.security import HTTPBase
from fastapi.testclient import TestClient

app = FastAPI()
security = HTTPBase(scheme="Other")

@app.get("/users/me")
def read_current_user(credentials = Depends(security)):
    return {"scheme": credentials.scheme, "credentials": credentials.credentials}

client = TestClient(app)
r = client.get("/users/me", headers={"Authorization": "Other  foobar "})
print(r.json())
```

## Expected

```
{"scheme": "Other", "credentials": "foobar"}
```

## Actual

```
{"scheme": "Other", "credentials": " foobar "}
```

The same happens for bearer tokens: a request carrying
`Authorization: Bearer  testtoken ` yields the token `" testtoken "` rather than
`"testtoken"`.

## Notes

The scheme itself is parsed correctly — only the credentials portion retains the
surrounding whitespace. Whatever parses the header value should return
credentials without leading or trailing whitespace, and the existing behaviour
for well-formed headers must not change.
