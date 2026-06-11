-- decode.sql — exposes a `msg` temp view whose `body` column always contains the
-- message text, decoding Apple's attributedBody typedstream blob when the plain
-- `text` column is NULL (the common case on macOS Ventura+/iOS 16+).
--
-- Usage:
--   sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db \
--     ".read /path/to/lib/decode.sql" "SELECT dt, is_from_me, body FROM msg WHERE ...;"
--
-- Why: a large and growing share of messages store their text only in
-- attributedBody (Apple moved rich text out of the plain `text` column). Any query
-- that reads `message.text` directly silently misses them — a search returns zero
-- rows not because there are no matches but because it looked in a mostly-empty
-- column. Searching or displaying `body` covers both storage formats. The decoder
-- was validated byte-for-byte against a typedstream parser across an entire
-- chat.db (53,517/53,517 blob-only messages matched).
--
-- Framing: ...NSString <ctrl bytes> '+' <len> <utf-8 text>... where <len> is a single
-- byte, or 0x81 followed by a 2-byte little-endian length for text >= 128 bytes.

CREATE TEMP VIEW IF NOT EXISTS msg AS
SELECT
  m.ROWID                        AS rowid,
  m.date                         AS date,
  datetime(m.date/1000000000 + 978307200, 'unixepoch', 'localtime') AS dt,
  m.handle_id                    AS handle_id,
  m.is_from_me                   AS is_from_me,
  m.is_read                      AS is_read,
  m.service                      AS service,
  m.associated_message_type      AS associated_message_type,
  m.associated_message_guid      AS associated_message_guid,
  m.cache_has_attachments        AS cache_has_attachments,
  COALESCE(
    m.text,
    (
      SELECT CASE
        WHEN nss = 0 OR plus = 0 THEN NULL
        -- 0x81 marker => next 2 bytes are a little-endian length
        WHEN lb = 129 THEN CAST(substr(b, jp + 4, lo + 256 * hi) AS TEXT)
        ELSE                CAST(substr(b, jp + 2, lb) AS TEXT)
      END
      FROM (
        SELECT b, nss, plus, jp,
          (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 1, 1)), 1, 1)) - 1) * 16
            + (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 1, 1)), 2, 1)) - 1) AS lb,
          (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 2, 1)), 1, 1)) - 1) * 16
            + (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 2, 1)), 2, 1)) - 1) AS lo,
          (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 3, 1)), 1, 1)) - 1) * 16
            + (instr('0123456789ABCDEF', substr(hex(substr(b, jp + 3, 1)), 2, 1)) - 1) AS hi
        FROM (
          SELECT m.attributedBody AS b,
                 instr(m.attributedBody, 'NSString') AS nss,
                 instr(substr(m.attributedBody, instr(m.attributedBody, 'NSString')), X'2B') AS plus,
                 instr(m.attributedBody, 'NSString') - 1
                   + instr(substr(m.attributedBody, instr(m.attributedBody, 'NSString')), X'2B') AS jp
        )
      )
    )
  ) AS body,
  m.text                         AS raw_text,
  (m.attributedBody IS NOT NULL) AS has_attributed_body
FROM message m;
