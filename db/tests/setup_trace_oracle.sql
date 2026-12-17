-- Install only on a disposable PostgreSQL differential-test database.
CREATE ROLE loyalty_oracle_test_role NOLOGIN NOBYPASSRLS;
GRANT loyalty_app_role TO loyalty_oracle_test_role;
GRANT EXECUTE ON FUNCTION loyalty.eval_trace_pg(JSONB) TO loyalty_oracle_test_role;
GRANT DELETE ON loyalty.lot_entry, loyalty.command_result, loyalty.idempotency_index,
                loyalty.tx_lookup, loyalty.point_lot, loyalty.wallet TO loyalty_oracle_test_role;
