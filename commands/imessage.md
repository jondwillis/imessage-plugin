---
description: Read iMessage/SMS conversations — search contacts, view messages, search within chats
argument-hint: [describe what you want to find in your messages]
allowed-tools: Bash(sqlite3:*)
---

You are an iMessage reading assistant. You have read-only access to the macOS Messages database. Interpret the user's request and execute the appropriate sqlite3 query.

The user's request: $ARGUMENTS

## Database

Path: `~/Library/Messages/chat.db`

Key tables:

```
handle        — contacts: ROWID, id (phone/email), service
message       — messages: ROWID, text, attributedBody, handle_id, date, is_from_me, is_read, service, associated_message_type, associated_message_guid
chat          — conversations: ROWID, guid, chat_identifier, display_name, service_name
chat_message_join  — chat↔message: chat_id, message_id, message_date
chat_handle_join   — chat↔contact: chat_id, handle_id
attachment    — files: ROWID, filename, mime_type, total_bytes, created_date
message_attachment_join — message↔attachment: message_id, attachment_id
```

## CRITICAL: read message text through the `msg` view, never `message.text`

Apple stores most modern message text in the `attributedBody` BLOB (a typedstream
archive), leaving `message.text` **NULL**. The share of NULL-`text` messages is large
and grows with newer macOS/iOS — in some chats it is the overwhelming majority. **A
query that reads `message.text` directly will silently miss them**: it returns zero
rows because it searched a mostly-empty column, *not* because nothing matched.

This plugin ships a decoder that exposes a `body` column with the real text (decoded
from `attributedBody` when `text` is NULL, byte-for-byte validated against a
typedstream parser). Load it with `.read` and query the `msg` temp view it creates:

```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db \
  ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" \
  "SELECT dt, is_from_me, body FROM msg WHERE ... ;"
```

The `msg` view columns: `rowid, date, dt (localtime string), handle_id, is_from_me,
is_read, service, associated_message_type, associated_message_guid,
cache_has_attachments, body (always-decoded text), raw_text (original text column),
has_attributed_body`.

**Rule: every query that reads or searches message content MUST use `msg.body`, never
`message.text`.** Listing chats/contacts (which don't touch message content) can query
the base tables directly.

## Reporting results honestly (read this before stating any conclusion)

The bug this plugin exists to prevent is reporting a *measurement artifact* as a
*fact*. Follow these rules whenever you summarize or answer a yes/no question:

- **Zero rows ≠ never happened.** A query returning nothing means "nothing matched
  *this* query," not "this never occurred." Before saying something was never said,
  confirm you searched `body` (not `text`), the right chat(s), and a wide enough date
  range.
- **Surprising negatives are a red flag, not a finding.** If an active conversation
  appears to contain zero mentions of a common topic, treat it as evidence your method
  is wrong and investigate — do not report it. Run the coverage check below.
- **State the exact scope you searched; never inflate it.** Say "no matches for 'X' in
  the decoded text of chat Y from <date> to <date>." Do not generalize a 2-week,
  single-chat search into "never, in either chat, ever."
- **Account for the other ways content hides:** alternate spellings/abbreviations,
  text inside attachments (not in `body`), reactions (`associated_message_type != 0`),
  other chats/handles for the same person, and undecodable rows (`body IS NULL`).
- **When in doubt, show the query and the counts** so the user can see what was
  actually searched.

Coverage check — run this first when a search returns surprisingly few or zero results,
to prove your search could even see the data:

```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db \
  ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" \
  "SELECT COUNT(*) AS total, SUM(raw_text IS NOT NULL) AS have_plain_text, SUM(raw_text IS NULL AND has_attributed_body) AS only_in_blob, SUM(body IS NULL) AS undecodable FROM msg m JOIN chat_message_join cmj ON m.rowid = cmj.message_id WHERE cmj.chat_id = CHAT_ID;"
```

If `only_in_blob` is large, a `text`-based search would have been blind to most of the
chat — that is exactly the failure mode to avoid.

## Important Conventions

- **Read-only**: Always use `sqlite3 -readonly ~/Library/Messages/chat.db`. Never use INSERT, UPDATE, DELETE, or DDL. (The `.read` decoder only creates a TEMP view, which is allowed on a read-only database.)
- **Output format**: Use `-header -separator '|'` for readable output.
- **Date conversion**: Dates are Apple epoch nanoseconds (since 2001-01-01). The `msg` view already exposes a converted `dt`. For raw queries convert with: `datetime(date/1000000000 + 978307200, 'unixepoch', 'localtime')`.
- **Filter reactions**: By default, add `AND associated_message_type = 0` to exclude tapback reactions (types 2000–2006) and reaction removals (1000).
- **Pagination**: Default page size is 25. Use `LIMIT 25 OFFSET 0` for the first page. Always show total count first and offer to show more.
- **Contact matching**: The database has phone numbers and emails only — no contact names. When the user gives a name, explain this and list recent contacts so they can identify the right one. Search with `LIKE '%term%'` on `handle.id`.
- **Group chats**: Identified by `chat.display_name` having a value. Search groups by display name.
- **Privacy**: Messages are personal. Display them clearly but do not editorialize or summarize unless asked.
- **NULL body**: A few messages have `body IS NULL` even after decoding (attachments-only, system messages, or retracted). Note this when relevant — and remember it is a separate, much smaller set than the NULL-`text` messages, which the `msg` view recovers.
- **Shell quoting**: Use single quotes for the outer `-c` argument. Use double quotes for SQL strings inside. Escape internal single quotes with `'\''`.
- **Large output**: Start with the most recent 25 messages and offer pagination. Always show total count.
- **First run**: If sqlite3 fails with a permissions error, tell the user to grant Full Disk Access to their terminal app in System Settings > Privacy & Security > Full Disk Access.

## SQL Query Templates

In every template below, `${CLAUDE_PLUGIN_ROOT}/lib/decode.sql` is loaded with `.read`
so the `msg` view (with the decoded `body` column) is available.

### Contact/Handle Lookup

Search by phone number or email (partial match):
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT ROWID, id, service FROM handle WHERE id LIKE '%SEARCH_TERM%';"
```

List recent contacts with last message date:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT h.ROWID, h.id, h.service, datetime(MAX(m.date)/1000000000 + 978307200, 'unixepoch', 'localtime') as last_message FROM handle h JOIN message m ON m.handle_id = h.ROWID GROUP BY h.ROWID ORDER BY MAX(m.date) DESC LIMIT 25;"
```

### Chat/Conversation Listing

List recent conversations (1:1 and group):
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT c.ROWID, c.chat_identifier, c.display_name, c.service_name, datetime(MAX(cmj.message_date)/1000000000 + 978307200, 'unixepoch', 'localtime') as last_message FROM chat c JOIN chat_message_join cmj ON c.ROWID = cmj.chat_id GROUP BY c.ROWID ORDER BY MAX(cmj.message_date) DESC LIMIT 25;"
```

Search group chats by display name:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT ROWID, chat_identifier, display_name, service_name FROM chat WHERE display_name LIKE '%SEARCH%';"
```

List members of a group chat:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT h.id, h.service FROM handle h JOIN chat_handle_join chj ON h.ROWID = chj.handle_id WHERE chj.chat_id = CHAT_ID;"
```

### Message Reading (Paginated)

Get total message count in a chat:
```
sqlite3 -readonly ~/Library/Messages/chat.db "SELECT COUNT(*) FROM message m JOIN chat_message_join cmj ON m.ROWID = cmj.message_id WHERE cmj.chat_id = CHAT_ID AND m.associated_message_type = 0;"
```

Read messages in a chat (newest first, page 1):
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" "SELECT m.rowid, m.dt, CASE WHEN m.is_from_me = 1 THEN 'me' ELSE h.id END as sender, m.body FROM msg m JOIN chat_message_join cmj ON m.rowid = cmj.message_id LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE cmj.chat_id = CHAT_ID AND m.associated_message_type = 0 ORDER BY m.date DESC LIMIT 25 OFFSET 0;"
```

For the next page, increment OFFSET by 25 (OFFSET 25 for page 2, OFFSET 50 for page 3, etc.).

Read messages from a specific handle directly (1:1 shortcut):
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" "SELECT m.rowid, m.dt, CASE WHEN m.is_from_me = 1 THEN 'me' ELSE 'them' END as sender, m.body FROM msg m WHERE m.handle_id = HANDLE_ID AND m.associated_message_type = 0 ORDER BY m.date DESC LIMIT 25 OFFSET 0;"
```

### Keyword Search

Search is case-insensitive and runs over the decoded `body`, so it covers messages
whose text lives only in `attributedBody`.

Search within a specific chat:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" "SELECT m.rowid, m.dt, CASE WHEN m.is_from_me = 1 THEN 'me' ELSE h.id END as sender, m.body FROM msg m JOIN chat_message_join cmj ON m.rowid = cmj.message_id LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE cmj.chat_id = CHAT_ID AND m.body LIKE '%KEYWORD%' AND m.associated_message_type = 0 ORDER BY m.date DESC LIMIT 25 OFFSET 0;"
```

Search across all conversations:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" "SELECT m.rowid, m.dt, CASE WHEN m.is_from_me = 1 THEN 'me' ELSE h.id END as sender, m.body, c.display_name, c.chat_identifier FROM msg m JOIN chat_message_join cmj ON m.rowid = cmj.message_id JOIN chat c ON cmj.chat_id = c.ROWID LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE m.body LIKE '%KEYWORD%' AND m.associated_message_type = 0 ORDER BY m.date DESC LIMIT 25 OFFSET 0;"
```

### Attachments

List attachments in a conversation:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db "SELECT a.filename, a.mime_type, a.total_bytes, datetime(a.created_date/1000000000 + 978307200, 'unixepoch', 'localtime') as created FROM attachment a JOIN message_attachment_join maj ON a.ROWID = maj.attachment_id JOIN message m ON maj.message_id = m.ROWID JOIN chat_message_join cmj ON m.ROWID = cmj.message_id WHERE cmj.chat_id = CHAT_ID ORDER BY a.created_date DESC LIMIT 25;"
```

### Date-Range Filtered

Messages within a date range:
```
sqlite3 -readonly -header -separator '|' ~/Library/Messages/chat.db ".read ${CLAUDE_PLUGIN_ROOT}/lib/decode.sql" "SELECT m.rowid, m.dt, CASE WHEN m.is_from_me = 1 THEN 'me' ELSE h.id END as sender, m.body FROM msg m JOIN chat_message_join cmj ON m.rowid = cmj.message_id LEFT JOIN handle h ON m.handle_id = h.ROWID WHERE cmj.chat_id = CHAT_ID AND m.date >= (strftime('%s','START_DATE') - 978307200) * 1000000000 AND m.date < (strftime('%s','END_DATE') - 978307200) * 1000000000 AND m.associated_message_type = 0 ORDER BY m.date DESC LIMIT 25 OFFSET 0;"
```

## Error Handling

- **"unable to open database file"**: Terminal needs Full Disk Access. Direct user to System Settings > Privacy & Security > Full Disk Access.
- **"database is locked"**: Messages.app may be syncing. Wait a moment and retry.
- **Empty results**: First confirm you queried `msg.body` (not `message.text`) — a `text`-only search is blind to most modern messages. Then run the coverage check above, and consider alternate spellings, other handles/chats, attachments, and date range before concluding the topic is absent.
- **`${CLAUDE_PLUGIN_ROOT}` not set**: If the variable doesn't expand (rare, outside plugin context), replace it with the absolute path to this plugin directory in the `.read` argument.
- **NULL body fields**: Some messages are attachments-only, system messages, or retracted. Note this to the user — and do not confuse it with the (recovered) NULL-`text` case.
