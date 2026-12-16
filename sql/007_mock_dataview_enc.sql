-- DEMO ONLY: what the Data Platform side hands over (PAN already AES-256-CBC encrypted, IV separate).
-- Run after 002/003. Key = demo key from 006_demo.sql.
CREATE TABLE IF NOT EXISTS mock_source.mock_dataview_enc (
    record_id BIGINT PRIMARY KEY, pan_enc BYTEA, iv BYTEA, pan_hash VARCHAR(64),
    old_exp_date VARCHAR(4), new_exp_date VARCHAR(4));
TRUNCATE mock_source.mock_dataview_enc;
INSERT INTO mock_source.mock_dataview_enc
SELECT i.record_id,
       patch_exp.encrypt_iv(convert_to(i.card_no,'UTF8'),
           decode('00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff','hex'), x.iv, 'aes-cbc/pad:pkcs'),
       x.iv,
       encode(patch_exp.hmac(convert_to(i.card_no,'UTF8'),
           decode('00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff','hex'),'sha256'),'hex'),
       i.exp_date,
       to_char(to_date('01'||a.exp_date,'DDMMYY') - interval '1 month','MMYY')
FROM mock_source.mock_dataview i
JOIN mock_source.mock_dataview a ON a.customer_id=i.customer_id AND a.card_status='ACTIVE'
CROSS JOIN LATERAL (SELECT patch_exp.gen_random_bytes(16) AS iv) x
WHERE i.card_status='INACTIVE';
