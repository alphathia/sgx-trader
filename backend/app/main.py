from fastapi import FastAPI, Depends
from sqlalchemy.orm import Session
from .db import SessionLocal
from .models import Security

app = FastAPI(title="SGX Trader API", version="0.1")

def get_db():
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()

@app.get("/healthz")
def healthz():
    return {"status": "ok"}

@app.get("/securities")
def list_securities(limit: int = 50, db: Session = Depends(get_db)):
    rows = (
        db.query(Security)
        .order_by(Security.ticker.asc())
        .limit(max(1, min(limit, 500)))
        .all()
    )
    return [
        {
            "id": str(r.id),
            "ticker": r.ticker,
            "name": r.name,
            "currency": r.currency,
            "instrument_type": r.instrument_type,
            "board_lot": r.board_lot,
        }
        for r in rows
    ]
