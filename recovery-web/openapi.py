#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
"""The recovery API as OpenAPI 3.1, built from actions.json.

It prints the spec: the recovery build writes it to openapi.json, which the
server serves as a file.
"""

import json

# The values a parameter kind accepts. The server checks the same rules.
NAME = r"@[A-Za-z0-9._+-]+"
PATTERNS = {
    "profile": f"^{NAME}$",
    # @snapshots/@X_..., @stock-snapshots/@X_stock, or a bare name.
    "snapshot": f"^({NAME}/)?{NAME}$",
    "name": f"^{NAME}$",
    "boot": r"^[0-9a-f]{32}$",
    "build": r"^[0-9]{1,7}$",
    "entry": r"^[A-Za-z0-9._+@-]+\.conf$",
}

ERROR = {"$ref": "#/components/responses/Error"}
JOB = {"$ref": "#/components/schemas/Job"}

# What a value of each kind is, beyond its pattern.
KIND_TEXT = {
    "profile": "A profile, such as @Minimal.",
    "snapshot": "A snapshot, such as @snapshots/@Minimal_2026-12-08.",
    "name": "A new profile name: @ and letters, digits, . _ + -.",
    "boot": "A boot ID, 32 hex digits.",
    "build": "A build number.",
    "entry": "A boot entry's file name in /boot/loader/entries.",
    "volume": "A volume to mount.",
    "mount": "A mount point the recovery made.",
    "conf": "A boot entry's whole text: comments, blank lines and \"key value\" lines, at most 8192 characters.",
    "upload": "The id POST /api/upload returned for the file.",
    "secret": "A secret; job listings show it as ***.",
    "text": "Text, one line, not starting with -.",
    "note": "Text a person writes, several lines allowed, at most 2000 characters.",
}

EXAMPLES = {
    "profile": "@Minimal",
    "snapshot": "@snapshots/@Minimal_2026-12-08",
    "name": "@Minimal-Copy",
    "boot": "0123456789abcdef0123456789abcdef",
    "build": "1371",
    "entry": "flipperos-Minimal-7.4.0+3.conf",
    "volume": "/dev/sda3",
    "mount": "/mnt/recovery/@Minimal",
    "upload": "71cdb73304511054",
    "text": "MyNetwork",
    "note": "The screen stayed black after the update.",
}


def param_schema(p, listed):
    kind = p["kind"]
    desc = [p["label"] + "."]
    schema = {"type": "string"}
    if kind == "choice":
        schema["enum"] = [v for v, _ in p["options"]]
        desc.append("; ".join(f"{v}: {label}" for v, label in p["options"]) + ".")
    elif kind in PATTERNS:
        schema["pattern"] = PATTERNS[kind]
    if kind in KIND_TEXT:
        desc.append(KIND_TEXT[kind])
    if kind in listed:
        desc.append(f"One of GET /api/choices/{kind}.")
    if kind == "secret":
        schema["format"] = "password"
    if kind == "choice":
        schema["examples"] = [p["options"][0][0]]
    elif kind in EXAMPLES:
        schema["examples"] = [EXAMPLES[kind]]
    if kind == "note":
        schema["maxLength"] = 2000
    elif kind != "conf":
        schema["maxLength"] = 256
    schema["description"] = " ".join(desc)
    return schema


def body_schema(params, listed):
    return {
        "type": "object",
        "additionalProperties": False,
        "properties": {p["name"]: param_schema(p, listed) for p in params},
        "required": [p["name"] for p in params if not p.get("optional")],
    }


def query_params(params, listed):
    return [{"name": p["name"], "in": "query", "required": not p.get("optional"),
             "schema": param_schema(p, listed)} for p in params]


def action_text(a):
    text = a.get("help", "")
    if a.get("confirm"):
        text += f"\n\nThe page asks before it runs this: \"{a['confirm']}\""
    if a.get("exclusive"):
        text += "\n\nOnly one such job runs at a time; another gets 409."
    return text


def spec(cat):
    """cat is actions.json as loaded."""
    listed = set(cat["choices"])
    titles = {g["id"]: g["title"] for g in cat["groups"]}
    paths = {}

    def op(path, method, **kw):
        paths.setdefault(path, {})[method] = kw

    op("/login", "post", tags=["Session"], summary="Log in", security=[],
       description="The root password, the same as for SSH. A JSON body gets a bearer token "
                   "back; a form body, as the page sends, gets the session cookie instead.",
       requestBody={"required": True, "content": {"application/json": {"schema": {
           "type": "object", "required": ["password"],
           "properties": {"password": {"type": "string", "format": "password"}}}}}},
       responses={"200": {"description": "Logged in", "content": {"application/json": {"schema": {
           "type": "object", "properties": {"token": {"type": "string"}}}}}},
           "401": ERROR})
    op("/logout", "post", tags=["Session"], summary="Log out",
       description="Ends the session the token or cookie names.",
       responses={"200": {"description": "Logged out"}})
    op("/session", "get", tags=["Session"], summary="Whether the session is valid",
       responses={"200": {"description": "Logged in"}, "401": ERROR})

    op("/overview", "get", tags=["Device"], summary="The device and what runs on it",
       description="Model, serial, versions, kernel, memory, battery, addresses and the Flipper OS filesystem.",
       responses={"200": {"description": "Overview", "content": {"application/json": {"schema": {"type": "object"}}}},
                  "401": ERROR})
    op("/actions", "get", tags=["Device"], summary="The tools, as the page builds itself from them",
       responses={"200": {"description": "Groups, actions and data queries",
                          "content": {"application/json": {"schema": {"type": "object"}}}}, "401": ERROR})
    op("/choices/{kind}", "get", tags=["Device"], summary="What a parameter of this kind can be now",
       parameters=[{"name": "kind", "in": "path", "required": True,
                    "schema": {"type": "string", "enum": sorted(listed)}}],
       responses={"200": {"description": "Values and their labels", "content": {"application/json": {"schema": {
           "type": "array", "items": {"type": "object", "properties": {
               "value": {"type": "string"}, "label": {"type": "string"}}}}}}},
           "401": ERROR, "404": ERROR})

    for name, d in cat["data"].items():
        op(f"/data/{name}", "get", tags=["Data"], operationId=f"data-{name}",
           summary=d.get("summary", name), description=d.get("help", ""),
           parameters=query_params(d.get("params", []), listed),
           responses={"200": {"description": "The script's JSON", "content": {"application/json": {"schema": {}}}},
                      "400": ERROR, "401": ERROR, "502": ERROR})

    for a in cat["actions"]:
        params = a.get("params", [])
        tag = titles.get(a["group"], a["group"])
        if "download" in a:
            op(f"/download/{a['id']}", "get", tags=[tag], operationId=a["id"], summary=a["title"],
               description=action_text(a), parameters=query_params(params, listed),
               responses={"200": {"description": f"The file, as {a['download']}",
                                  "content": {"application/octet-stream": {"schema": {
                                      "type": "string", "format": "binary"}}}},
                          "400": ERROR, "401": ERROR})
            continue
        body = {"required": bool(params), "content": {"application/json": {
            "schema": body_schema(params, listed)}}}
        op(f"/actions/{a['id']}", "post", tags=[tag], operationId=a["id"], summary=a["title"],
           description=action_text(a), requestBody=body,
           responses={"202": {"description": "Started; follow it under /jobs",
                              "content": {"application/json": {"schema": JOB}}},
                      "400": ERROR, "401": ERROR, "409": ERROR})

    job_id = [{"name": "id", "in": "path", "required": True, "schema": {"type": "string"}}]
    op("/jobs", "get", tags=["Jobs"], summary="The jobs, newest first",
       responses={"200": {"description": "Jobs", "content": {"application/json": {"schema": {
           "type": "array", "items": JOB}}}}, "401": ERROR})
    op("/jobs/{id}", "get", tags=["Jobs"], summary="One job", parameters=job_id,
       responses={"200": {"description": "The job", "content": {"application/json": {"schema": JOB}}},
                  "401": ERROR, "404": ERROR})
    op("/jobs/{id}/output", "get", tags=["Jobs"], summary="The job's output",
       description="Plain text, streamed until the job ends. Only the last 256 KiB is kept; "
                   "`from` is a byte offset into the whole output.",
       parameters=job_id + [{"name": "from", "in": "query", "schema": {"type": "integer", "minimum": 0}}],
       responses={"200": {"description": "Output", "content": {"text/plain": {"schema": {"type": "string"}}}},
                  "401": ERROR, "404": ERROR})
    op("/jobs/{id}/cancel", "post", tags=["Jobs"], summary="Stop a job", parameters=job_id,
       responses={"200": {"description": "The job", "content": {"application/json": {"schema": JOB}}},
                  "401": ERROR, "404": ERROR})

    upload = {"type": "object", "properties": {
        "id": {"type": "string"}, "name": {"type": "string"},
        "bytes": {"type": "integer"}, "sha256": {"type": "string"}}}
    op("/upload", "post", tags=["Files"], summary="Send a file for an action to use",
       description="One file at a time, kept in RAM, at most 256 MiB; a new one replaces it. "
                   "Pass the id it returns to a parameter that takes a file, such as manual-update's file.",
       parameters=[{"name": "name", "in": "query", "schema": {"type": "string"},
                    "description": "The file's name; manual-update checks it against the part."}],
       requestBody={"required": True, "content": {"application/octet-stream": {"schema": {
           "type": "string", "format": "binary"}}}},
       responses={"200": {"description": "Received", "content": {"application/json": {"schema": upload}}},
                  "401": ERROR, "409": ERROR, "413": ERROR, "507": ERROR})
    op("/upload", "get", tags=["Files"], summary="The file sent last, or null",
       responses={"200": {"description": "The file", "content": {"application/json": {"schema": {
           "oneOf": [upload, {"type": "null"}]}}}}, "401": ERROR})

    tags = [{"name": "Session"}, {"name": "Device"}, {"name": "Data"},
            *({"name": g["title"]} for g in cat["groups"]), {"name": "Jobs"}, {"name": "Files"}]
    return {
        "openapi": "3.1.0",
        "info": {
            "title": "Flipper OS Recovery API",
            "version": "1",
            "description": "What the recovery web page does, for any client. Log in with "
                           "POST /api/login and send the token as `Authorization: Bearer <token>`. "
                           "The page itself uses a cookie, and its POSTs carry `X-Recovery: 1`.",
        },
        "servers": [{"url": "/api"}],
        "security": [{"bearer": []}, {"cookie": []}],
        "tags": tags,
        "paths": paths,
        "components": {
            "securitySchemes": {
                "bearer": {"type": "http", "scheme": "bearer"},
                "cookie": {"type": "apiKey", "in": "cookie", "name": "recovery_session",
                           "description": "The page's session. A POST with it also needs the header X-Recovery: 1."},
            },
            "schemas": {
                "Job": {"type": "object", "properties": {
                    "id": {"type": "string"}, "action": {"type": "string"}, "title": {"type": "string"},
                    "args": {"type": "array", "items": {"type": "string"}},
                    "started": {"type": "number", "description": "Unix time"},
                    "state": {"type": "string", "enum": ["running", "ok", "failed", "cancelled"]},
                    "code": {"type": ["integer", "null"], "description": "Exit status once it ended"}}},
            },
            "responses": {
                "Error": {"description": "Refused", "content": {"application/json": {"schema": {
                    "type": "object", "properties": {"error": {"type": "string"}}}}}},
            },
        },
    }


if __name__ == "__main__":
    import os
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "actions.json"),
              encoding="utf-8") as f:
        print(json.dumps(spec(json.load(f)), indent=2))
