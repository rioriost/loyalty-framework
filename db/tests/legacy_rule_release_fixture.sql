-- Load synthetic package observations, not the Lean results.
CREATE TABLE legacy_oracle.release_rule_case (
    id TEXT PRIMARY KEY,
    member_id TEXT NOT NULL UNIQUE,
    amount_jpy BIGINT,
    earned_at TIMESTAMPTZ,
    inclusive DATE,
    credit BIGINT NOT NULL CHECK (credit >= 0),
    earn_kind TEXT NOT NULL
);

INSERT INTO legacy_oracle.release_rule_case
SELECT * FROM jsonb_to_recordset(:'observations'::jsonb) AS o(
    id TEXT, member_id TEXT, amount_jpy BIGINT, earned_at TIMESTAMPTZ,
    inclusive DATE, credit BIGINT, earn_kind TEXT
);

INSERT INTO legacy_oracle.t_kaiin_mst (
    kaiin_no, kanji_name, email_addr, tel_no, total_point_zan, nyukai_dt, last_upd_scn
)
SELECT member_id, 'Synthetic', 'synthetic@example.invalid', '000-0000', credit,
       '1970-01-01T00:00:00+09:00', 1
FROM legacy_oracle.release_rule_case;

INSERT INTO legacy_oracle.t_point_zan_ym (
    kaiin_no, yukokigen_ym, source_denpyo_no, earned_dt,
    oracle_inclusive_expiry_date, fuyo_point_su, zan_point_su
)
SELECT member_id, to_char(inclusive, 'YYYYMM'), member_id, earned_at, inclusive, credit, credit
FROM legacy_oracle.release_rule_case
WHERE credit > 0;

INSERT INTO legacy_oracle.t_point_hist (
    hist_seq, kaiin_no, denpyo_no, torihiki_kbn, point_su, taisyo_kingaku,
    yukokigen_ym, target_lot_key, hassei_dt, ora_scn
)
SELECT row_number() OVER (ORDER BY id), member_id, member_id, earn_kind, credit,
       COALESCE(amount_jpy, 0), to_char(inclusive, 'YYYYMM'),
       'ora_lot_' || member_id || '_' || to_char(inclusive, 'YYYYMM') || '_' || member_id,
       earned_at, 1
FROM legacy_oracle.release_rule_case
WHERE credit > 0;
