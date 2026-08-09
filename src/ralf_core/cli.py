from __future__ import annotations

import argparse
import sys
import uuid

from . import __version__
from .config import load_config
from .conversation import ConversationService
from .database import Database
from .model_client import ModelClient, ModelError
from .repository import ConversationNotFound, ConversationRepository


def _components():
    config = load_config()
    database = Database(config.database)
    repository = ConversationRepository(database)
    model = ModelClient(config.model)
    service = ConversationService(repository, model, config.conversation, config.system_prompt)
    return database, repository, model, service


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="ralf")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status")
    ask = commands.add_parser("ask")
    ask.add_argument("--conversation", type=uuid.UUID)
    ask.add_argument("message")
    commands.add_parser("conversations")
    show = commands.add_parser("show")
    show.add_argument("conversation", type=uuid.UUID)
    commands.add_parser("chat")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    database, repository, model, service = _components()
    try:
        if args.command == "status":
            print(f"Core {__version__} ready")
            print(f"Database {'ready' if database.ready() else 'unavailable'}")
            print(f"Model {'ready' if model.health() else 'unavailable'}")
            config = getattr(model, "config", None)
            if config is not None:
                print(f"Model provider {config.provider}")
                print(f"Main model {config.model}")
                print(f"Thinking enabled {'yes' if config.thinking is not False else 'no'}")
            print(f"Conversations {repository.count()}")
            return 0 if database.ready() and model.health() else 1
        if args.command == "ask":
            conversation_id, answer = service.ask(args.message, args.conversation)
            print(answer)
            print(f"Conversation-ID: {conversation_id}")
            return 0
        if args.command == "conversations":
            for item in repository.list():
                print(f"{item.id}\t{item.title or '-'}\t{item.status}\t{item.updated_at.isoformat()}\t{item.message_count}")
            return 0
        if args.command == "show":
            for message in repository.messages(args.conversation):
                print(f"{message.sequence} {message.role}: {message.content}")
            return 0
        if args.command == "chat":
            return _chat(service)
    except (ConversationNotFound, ValueError, ModelError) as error:
        print(f"Fehler: {error}", file=sys.stderr)
        return 1
    return 2


def _chat(service: ConversationService) -> int:
    conversation_id = None
    print("RALF Chat (/new für neue Unterhaltung, /exit zum Beenden)")
    while True:
        try:
            message = input("> ").strip()
        except EOFError:
            return 0
        if message == "/exit":
            return 0
        if message == "/new":
            conversation_id = None
            continue
        if not message:
            continue
        conversation_id, answer = service.ask(message, conversation_id)
        print(answer)


if __name__ == "__main__":
    raise SystemExit(main())
