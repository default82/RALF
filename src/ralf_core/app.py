from __future__ import annotations

import hmac
import secrets
import uuid

from flask import Flask, abort, jsonify, redirect, render_template, request, url_for

from .config import Config, load_config
from . import __version__
from .conversation import ConversationService
from .database import Database
from .model_client import ModelClient, ModelError
from .repository import ConversationNotFound, ConversationRepository


def create_app(config: Config | None = None, *, repository=None, model=None) -> Flask:
    config = config or load_config()
    database = Database(config.database)
    repository = repository or ConversationRepository(database)
    model = model or ModelClient(config.model)
    service = ConversationService(repository, model, config.conversation, config.system_prompt)
    csrf_token = secrets.token_urlsafe(32)
    app = Flask(__name__)

    @app.before_request
    def loopback_and_csrf():
        host = request.host.partition(":")[0].strip("[]")
        if host not in {"127.0.0.1", "localhost", "::1"}:
            abort(400)
        if request.method == "POST" and not hmac.compare_digest(request.form.get("csrf_token", ""), csrf_token):
            abort(400)

    @app.context_processor
    def inject_csrf():
        return {"csrf_token": csrf_token}

    @app.get("/")
    def index():
        return render_template("index.html", conversations=repository.list())

    @app.post("/conversation/new")
    def new_conversation():
        try:
            conversation_id, _ = service.ask(request.form.get("message", ""))
        except (ValueError, ModelError):
            abort(503)
        return redirect(url_for("conversation", conversation_id=conversation_id), code=303)

    @app.get("/conversation/<uuid:conversation_id>")
    def conversation(conversation_id):
        try:
            item = repository.get(conversation_id)
            messages = repository.messages(conversation_id)
        except ConversationNotFound:
            abort(404)
        return render_template("conversation.html", conversation=item, messages=messages)

    @app.post("/conversation/<uuid:conversation_id>/message")
    def append_message(conversation_id):
        try:
            service.ask(request.form.get("message", ""), conversation_id)
        except ConversationNotFound:
            abort(404)
        except (ValueError, ModelError):
            abort(503)
        return redirect(url_for("conversation", conversation_id=conversation_id), code=303)

    def status_payload():
        database_ready = database.ready() if isinstance(repository, ConversationRepository) else True
        model_ready = model.health()
        return {
            "core": "ready" if database_ready and model_ready else "degraded",
            "database": "ready" if database_ready else "unavailable",
            "model": "ready" if model_ready else "unavailable",
            "conversations": repository.count(),
            "version": __version__,
            "model_provider": config.model.provider,
            "main_model": config.model.model,
            "thinking_enabled": config.model.thinking is not False,
            "vision_input": False,
            "audio_input": False,
            "speech_output": False,
            "memory_retrieval": False,
        }

    @app.get("/healthz")
    def healthz():
        payload = status_payload()
        return jsonify(payload), 200 if payload["core"] == "ready" else 503

    @app.get("/api/v1/status")
    def api_status():
        return jsonify(status_payload())

    @app.get("/api/v1/conversations")
    def api_conversations():
        return jsonify([_conversation_json(item) for item in repository.list()])

    @app.get("/api/v1/conversations/<uuid:conversation_id>")
    def api_conversation(conversation_id):
        try:
            item = repository.get(conversation_id)
            messages = repository.messages(conversation_id)
        except ConversationNotFound:
            abort(404)
        return jsonify({**_conversation_json(item), "messages": [_message_json(message) for message in messages]})

    return app


def _conversation_json(item):
    return {
        "id": str(item.id), "title": item.title, "status": item.status,
        "revision": item.revision, "created_at": item.created_at.isoformat(),
        "updated_at": item.updated_at.isoformat(), "message_count": item.message_count,
    }


def _message_json(item):
    return {
        "id": str(item.id), "sequence": item.sequence, "role": item.role,
        "status": item.status, "content": item.content, "created_at": item.created_at.isoformat(),
        "completed_at": item.completed_at.isoformat(),
    }
