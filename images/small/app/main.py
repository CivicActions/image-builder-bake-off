import os

import pandas as pd
from fastapi import FastAPI
from sqlalchemy import create_engine, text

from app.version import BUILD_MARKER

app = FastAPI(title="bakeoff-small")
engine = create_engine(os.environ.get("DATABASE_URL", "sqlite://"))


@app.get("/healthz")
def healthz():
    return {"ok": True, "build": BUILD_MARKER}


@app.get("/stats")
def stats():
    with engine.connect() as conn:
        conn.execute(text("SELECT 1"))
    df = pd.DataFrame({"x": range(10)})
    return {"mean": float(df["x"].mean())}
