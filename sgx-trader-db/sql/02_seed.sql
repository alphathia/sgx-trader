-- 02_seed.sql
-- Minimal seed to get you going (exchange, tick table shell, ^STI, fee model)

SET search_path = trading, public;

-- Exchange
INSERT INTO exchanges (code, name, timezone)
VALUES ('SGX','Singapore Exchange','Asia/Singapore')
ON CONFLICT (code) DO NOTHING;

-- Tick size table container (you can load actual rules later)
INSERT INTO tick_size_tables (name)
VALUES ('SGX_EQUITIES_2025')
ON CONFLICT (name) DO NOTHING;

-- Example: STI index as a security
INSERT INTO securities (ticker, name, exchange_id, currency, instrument_type, board_lot)
SELECT '^STI','Straits Times Index', e.id, 'SGD','INDEX', 1
FROM exchanges e WHERE e.code='SGX'
ON CONFLICT (ticker) DO NOTHING;

-- (Optional) seed the STI ETF as a benchmark reference (often used in KPIs)
INSERT INTO securities (ticker, name, exchange_id, currency, instrument_type, board_lot)
SELECT 'ES3.SI','SPDR Straits Times Index ETF', e.id, 'SGD','ETF', 1
FROM exchanges e WHERE e.code='SGX'
ON CONFLICT (ticker) DO NOTHING;

-- Default fee model (placeholder numbers; adjust in-app)
INSERT INTO fee_model (name, currency, commission_bps, min_fee, trading_fee_bps, clearing_fee_bps, gst_rate, notes)
VALUES ('SGX_Default_2025','SGD', 25.0, 2.50, 2.0, 0.1, 9.0, 'Example only')
ON CONFLICT (name) DO NOTHING;
