import json
import os
from pathlib import Path
from tempfile import NamedTemporaryFile

from dotenv import load_dotenv

from .jobs import timestamp
from .storage import Storage

ROOT = Path(__file__).resolve().parent.parent


def database_path() -> Path:
    load_dotenv(ROOT / ".env")
    return ROOT / (os.getenv("SQLITE_DB_PATH") or "data/pixiv_tags.db")


def export_document(storage: Storage | None) -> dict:
    return {"timestamp": timestamp(), "tags": storage.export_reviewed() if storage else {}}


def export_file(database: Path, output: Path) -> None:
    storage = Storage(database) if database.exists() else None
    if storage:
        storage.init()
    document = export_document(storage)
    if not document["tags"] and output.exists():
        raise ValueError(f"没有已审核的译文，保留已有文件：{output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(dir=output.parent, mode="w", encoding="utf-8", delete=False) as file:
        try:
            json.dump(document, file, ensure_ascii=False, indent=2)
            file.write("\n")
            file.close()
            os.replace(file.name, output)
        finally:
            Path(file.name).unlink(missing_ok=True)
    print(f"{output} · {len(document['tags'])} 个标签")
