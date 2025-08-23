from sqlalchemy import Column, String, Integer, Enum, ForeignKey, CHAR
from sqlalchemy.dialects.postgresql import UUID
from sqlalchemy.orm import declarative_base

Base = declarative_base()

# Mirror only what's needed for the demo (securities table subset)
class Security(Base):
    __tablename__ = "securities"
    __table_args__ = {"schema": "trading"}

    id = Column(UUID(as_uuid=True), primary_key=True)
    ticker = Column(String, nullable=False, unique=True)
    name = Column(String)
    currency = Column(CHAR(3), nullable=False)
    instrument_type = Column(Enum("EQUITY", "ETF", "INDEX", name="instrument_type"), nullable=False)
    board_lot = Column(Integer, nullable=False)
