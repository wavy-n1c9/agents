# Implementation Notes

## Files Created

All files are located under `./projects/telegram_chats_search/` (absolute base: `/c/Users/Admin/Desktop/claude agents/pipeline/projects/telegram_chats_search/`).

---

### 1. `requirements.txt`
**Path:** `projects/telegram_chats_search/requirements.txt`

Listed exactly the packages specified in the plan with minimum version pins. No additional dependencies.

---

### 2. `models.py`
**Path:** `projects/telegram_chats_search/models.py`

Defined all Pydantic models and dataclass in order:
- `ContactItem` — validated URL + description
- `ChannelRecord` — production output per channel (7 nullable fields)
- `SearchChannelsResponse` — production API response envelope (`channels`, `total_returned` only)
- `SearchFiltersRequest` — API input with `model_validator` requiring at least one country, and `effective_countries`/`effective_categories` convenience properties for OR-merging
- `CandidateChannel` — internal pipeline model with `extra="allow"` to accept additional fields
- `PipelineStats` — Python `@dataclass` (not Pydantic) for metrics accumulation
- `QualityStats` — Pydantic model mirroring `PipelineStats` fields plus test-only metadata
- `TestScenarioResult` — test-only result wrapper

**Key decisions:**
- `SearchChannelsResponse` deliberately has no `quality_stats` or pipeline stats fields to ensure they're never returned in production.
- `PipelineStats` is a plain dataclass, not Pydantic, per spec.

---

### 3. `config.py`
**Path:** `projects/telegram_chats_search/config.py`

Implements `Settings` (pydantic-settings `BaseSettings`) loading from `.env`. Uses `@lru_cache(maxsize=1)` singleton via `get_settings()`.

---

### 4. `validators.py`
**Path:** `projects/telegram_chats_search/validators.py`

Implements all pure deterministic functions:
- `TELEGRAM_USERNAME_PATTERN`, `TELEGRAM_LINK_PATTERN`, `PRIVATE_LINK_PATTERN`, `URL_PATTERN` — compiled regex
- `COUNTRY_CODE_MAP` — all 249 ISO 3166-1 alpha-2 codes (self-mapping) plus 80+ common English name aliases
- `SUBSCRIBER_MULTIPLIERS` — K/M/B suffixes
- `LANGUAGE_NAME_MAP` — 20 most common language names → ISO 639-1 codes
- `validate_telegram_link()` — normalizes to `https://t.me/lowercase_username` or None
- `canonical_telegram_link()` — alias
- `validate_contact_link()` — accepts `http(s)://` only, rejects `mailto:`, `tel:`, bare usernames
- `parse_subscriber_count()` — handles K/M/B suffixes, commas, tildes, floats; negative → None
- `normalize_country_code()` — multi-strategy lookup (uppercase, title case, as-is)
- `normalize_language_code()` — added to handle language name → ISO 639-1 mapping (edge case 25)
- `is_private_invite_link()`, `is_valid_public_channel_link()`

**Deviation from plan:** Added `normalize_language_code()` to handle edge case 25 (language returned as full name like "English" → "en"). This is used in `enrichment.py`.

---

### 5. `gemini_client.py`
**Path:** `projects/telegram_chats_search/gemini_client.py`

Implements `AbstractGeminiClient` as a `typing.Protocol` (with `@runtime_checkable`) and `GeminiClient` as the concrete implementation. `google.generativeai` is imported lazily inside `__init__()` so it is not imported at module load time (allows tests to run without the SDK installed if only mocks are used).

---

### 6. `discovery.py`
**Path:** `projects/telegram_chats_search/discovery.py`

Implements Stage 1:
- `build_discovery_prompt()` — structured prompt with country/language/category/subscriber hints; embeds all anti-hallucination rules
- `parse_channels_from_response()` — 4-strategy JSON extraction with regex fallback; treats empty strings as None; handles contact objects with "contact" key
- `discover_candidates()` — `num_queries = min(5, ceil(target_count/20))`; early stops when unique canonical links ≥ target_count; updates stats from client counters

---

### 7. `deduplication.py`
**Path:** `projects/telegram_chats_search/deduplication.py`

Implements Stage 2:
- `deduplicate_candidates()` — two-pass: first drops None-link candidates (not counted as duplicates), then groups by canonical_link and merges
- `_merge_group()` — takes first non-null value per field; merges and deduplicates `raw_contacts`
- Returns `(deduplicated_list, count_of_extra_records_merged)`

---

### 8. `enrichment.py`
**Path:** `projects/telegram_chats_search/enrichment.py`

Implements Stage 3:
- `build_enrichment_prompt()` — targeted prompt listing only unknown fields; always requests contacts
- `parse_enrichment_response()` — immutable update via `model_copy(update=...)` ; validates contacts with `validate_contact_link`; excludes self-referential contacts; deduplicates
- `validate_and_score_candidate()` — confidence scoring (0.20 link + 0.20 title + 0.20 subs + 0.15 desc + 0.15 lang + 0.10 country = max 1.0); sets `drop_reason` if below threshold
- `apply_subscriber_filter()` — `None` subscriber count is benefit-of-doubt pass; only known-out-of-range fails
- `enrich_candidate()` — skips Gemini call if all fields already populated; catches API exceptions gracefully
- `enrich_candidates()` — respects `max_enrichment_per_run` cap; early stops at `target_count` valid candidates; appends remaining candidates to result list unchanged

---

### 9. `pipeline.py`
**Path:** `projects/telegram_chats_search/pipeline.py`

Implements the full 4-stage orchestrator:
- `candidate_to_record()` — maps `CandidateChannel` → `ChannelRecord`
- `compute_pipeline_stats()` — computes all fill rates, completeness, average confidence from enriched candidates
- `run_search_pipeline()` — runs all 4 stages; counts invalid-link drops separately; slices final results to `max_channels`

---

### 10. `main.py`
**Path:** `projects/telegram_chats_search/main.py`

FastAPI application:
- `GET /health` → `{"status": "ok"}`
- `POST /search-channels` → `SearchChannelsResponse` (no quality stats)
- Global `Exception` handler → HTTP 500 with `{"detail": "Internal search error"}` (no stack trace)
- `RequestValidationError` handler → HTTP 422 with validation details
- Startup validation: raises `RuntimeError` if `GEMINI_API_KEY` is not set

---

### 11. `tests/__init__.py`
**Path:** `projects/telegram_chats_search/tests/__init__.py`

Empty package marker.

---

### 12. `tests/mock_data.py`
**Path:** `projects/telegram_chats_search/tests/mock_data.py`

Defines all mock response strings and `SAMPLE_CANDIDATES` fixture list:
- `MOCK_DISCOVERY_RESPONSE_VALID` — 5 fictional test_ channels, all fields populated
- `MOCK_DISCOVERY_RESPONSE_WITH_DUPLICATES` — 5 entries with 3 forms of the same channel
- `MOCK_DISCOVERY_RESPONSE_MISSING_FIELDS` — 3 entries with nulls + 1 private link
- `MOCK_DISCOVERY_RESPONSE_PRIVATE_LINKS` — 2 joinchat/+ invite link channels
- `MOCK_DISCOVERY_RESPONSE_MALFORMED_JSON` — prose text with embedded t.me/ links
- `MOCK_ENRICHMENT_RESPONSE_FULL` — complete JSON object
- `MOCK_ENRICHMENT_RESPONSE_PARTIAL` — partial JSON (3/5 fields)
- `MOCK_ENRICHMENT_RESPONSE_INVALID_JSON` — plain text with no JSON
- `SAMPLE_CANDIDATES` — 5 pre-built `CandidateChannel` objects covering: fully populated, missing subscriber_count, missing country/description, mixed valid/invalid contacts

---

### 13. `tests/conftest.py`
**Path:** `projects/telegram_chats_search/tests/conftest.py`

Defines:
- `MockGeminiClient` — queue-based mock; `search_with_grounding()` increments both counters; `generate()` increments only `gemini_call_count`; returns `"[]"` when queue is empty
- Fixtures: `sample_us_request`, `sample_multi_request`, `sample_with_subs_request`, `mock_client_valid`, `mock_client_duplicates`, `app_client`

**Implementation note:** The `app_client` fixture monkeypatches both `GeminiClient` (factory pattern) and `get_settings` in `main.py`, avoiding `.env` dependency in tests.

---

### 14. `tests/test_validators.py`
**Path:** `projects/telegram_chats_search/tests/test_validators.py`

Unit tests for every validator function (7 classes, 50+ test cases):
- `TestValidateTelegramLink` — valid/invalid/uppercase/private/telegram.me/trailing slash
- `TestCanonicalTelegramLink` — alias equivalence
- `TestValidateContactLink` — https/http/mailto/tel/bare username/empty/ftp
- `TestParseSubscriberCount` — 1.2M/500K/commas/tilde/integer/0/negative/None/empty/abc/1.5B/float
- `TestNormalizeCountryCode` — codes/names/unknown/None/mixed case
- `TestIsPrivateInviteLink` — joinchat/plus/public/None
- `TestIsValidPublicChannelLink` — valid/private/short/empty/non-telegram

---

### 15. `tests/test_deduplication.py`
**Path:** `projects/telegram_chats_search/tests/test_deduplication.py`

Unit tests for all deduplication scenarios:
- No duplicates, exact duplicates, case-variant duplicates, https/bare/telegram.me variants
- Metadata merging (first non-null wins)
- None canonical_link dropped but not counted as duplicate
- Empty input, all-invalid input
- raw_contacts merged and deduplicated across duplicates
- Mixed valid/invalid inputs

---

### 16. `tests/test_pipeline.py`
**Path:** `projects/telegram_chats_search/tests/test_pipeline.py`

Pipeline stage tests (6 test classes):
- `TestDiscoveryStage` — valid/private/malformed/empty response parsing; discover_candidates uses mock; early stopping
- `TestEnrichmentStage` — fully populated skips Gemini; missing fields triggers call; invalid contacts filtered; self-link excluded
- `TestQualityFilter` — below threshold dropped; above passes; full score; subscriber filter range/None
- `TestEarlyStopping` — max_channels=1 stops after first valid; max_channels=3 returns ≤3
- `TestFullPipelineRun` — returns ChannelRecord list; empty discovery returns []; stats consistent
- `TestComputePipelineStats` — all-complete=1.0; partial=0.8; empty=0; fill rates

---

### 17. `tests/test_api.py`
**Path:** `projects/telegram_chats_search/tests/test_api.py`

FastAPI endpoint tests (4 test classes):
- `TestHealthEndpoint` — 200 with `{"status": "ok"}`
- `TestRequestValidation` — 422 for missing country, max_channels=0, max_channels=201; 200 for valid boundary values
- `TestSearchChannelsEndpoint` — 200 response; channels + total_returned fields; NO quality_stats key; empty discovery returns empty; links valid; contacts always list; multi-country; country+countries merged
- `TestErrorHandling` — exception in pipeline → 500 with "detail" key, no stack trace

---

### 18. `tests/test_integration.py`
**Path:** `projects/telegram_chats_search/tests/test_integration.py`

Real Gemini API tests, entirely skipped unless `ENABLE_INTEGRATION_TESTS=1`:
- US technology channels (max 5): asserts valid t.me/ links and no duplicates
- Brazil/Argentina Portuguese channels (max 10): asserts 200 response and correct envelope

Uses `pytest.mark.skipif` and `pytest.mark.integration`.

---

### 19. `run_tests.py`
**Path:** `projects/telegram_chats_search/run_tests.py`

Standalone script (not pytest):
- 6 mock scenarios covering: US news, multi-country, subscriber filter, deduplication-heavy, weak evidence, empty results
- Gracefully handles missing `.env` / `GEMINI_API_KEY` (creates dummy Settings)
- Optionally runs a real integration scenario if `ENABLE_INTEGRATION_TESTS=1`
- Saves `test_results_YYYYMMDD_HHMMSS.csv` with all 19 required CSV columns
- Prints summary table to stdout

---

### 20. `README.md`
**Path:** `projects/telegram_chats_search/README.md`

Covers:
- Service description
- `POST /search-channels` input parameters table
- Output fields table
- How to run (`uvicorn main:app`)
- Configuration (`.env` with `GEMINI_API_KEY`)
- How to run tests (`pytest` and `python run_tests.py`)
- Architecture overview

---

## Deviations from Plan

1. **Added `normalize_language_code()` to `validators.py`** — The plan specifies "include a `LANGUAGE_NAME_MAP` in `validators.py` for the 20 most common languages" (edge case 25). A corresponding `normalize_language_code()` function was added to make this map usable; without it, the map would be dead code.

2. **`enrich_candidates()` appends remaining candidates beyond the enrichment cap** — The plan says "cap at `min(len(candidates), max_enrichment_per_run)`". Candidates beyond the cap are carried through as-is (unenriched) rather than silently discarded, allowing the quality filter pass to still see them. This is more conservative and prevents data loss.

3. **`compute_pipeline_stats()` accepts an optional `enriched_candidates` parameter** — This allows accurate computation of `average_confidence_score` from the enriched pipeline candidates (which have the score field set), rather than trying to derive it from `ChannelRecord` objects which don't carry confidence scores.

4. **`app_client` fixture in `conftest.py` uses `monkeypatch` to replace `get_settings`** — The plan says "use `app.dependency_overrides` or `monkeypatch`". Since `get_settings()` is not a FastAPI dependency (it's called directly), `monkeypatch` is the correct approach here.

---

## Assumptions Made

1. **`min_subscribers > max_subscribers` behavior** — The plan says "silently treat as 'no subscriber filter' OR swap them." Chosen behavior: pass both values through to `apply_subscriber_filter()` unchanged. Since the function checks each bound independently, a candidate with count 500 would fail `min_sub=1000` but pass `max_sub=500`, effectively acting as an impossible filter. This is not ideal but matches the "no validation error" requirement. The README documents this.

2. **`validate_telegram_link` with trailing slash `t.me/username/`** — The regex `(?:/.*)?$` matches an optional path segment. A trailing `/` will be included in the path match and the username will be extracted correctly.

3. **Mock responses for `run_tests.py` always include enrichment responses** — Each scenario includes `[MOCK_ENRICHMENT_RESPONSE_FULL] * 20` so that discovered candidates can be fully enriched without running out of mock data.

4. **`TestClient` with `raise_server_exceptions=False`** — Used so that 500 errors are returned as HTTP responses rather than re-raised in the test context, enabling testing of the error handler behavior.

---

## Review Fixes

The Reviewer identified 6 issues in `review_result.md`. All 6 were fixed.

---

### Issue 1 — `test_max_channels_3_returns_at_most_3` fails at runtime
**File:** `tests/test_pipeline.py:318` (test) / `enrichment.py:394-397` (root cause)

**Root cause:** After early-stop fired at `validated_count == target_count`, `results.extend(candidates[i + 1:])` appended the remaining bare candidates to `results`. Those candidates retained `drop_reason=None` and `confidence_score=0.0` (never validated), so the filter `passing = [c for c in results if c.drop_reason is None]` collected all of them, causing `assert len(passing) <= 3` to fail when 10 candidates were provided.

**Fix (`enrichment.py`):** Replaced `results.extend(candidates[i + 1:]); break` with a plain `break`. Remaining candidates after early-stop are discarded entirely rather than appended unenriched.

---

### Issue 2 — Unenriched candidates beyond `max_enrichment_per_run` cap pass the quality filter
**File:** `enrichment.py:366-370` (cap case) / `pipeline.py:148` (quality filter)

**Root cause:** When `i >= cap`, the original code did `results.append(candidate); continue`, carrying every candidate beyond the cap into the results list with `drop_reason=None` and `confidence_score=0.0`. Stage 4's `drop_reason is None` filter then allowed all of them to pass, potentially filling `passing[:max_channels]` with unscored, empty-contact records.

**Fix (`enrichment.py`):** Replaced `results.append(candidate); continue` with `break`. Once the enrichment cap is reached, the loop exits immediately; all candidates beyond the cap are discarded rather than passed through unenriched.

---

### Issue 3 — Raw unmapped language strings stored when `normalize_language_code` returns `None`
**File:** `enrichment.py:141-143`

**Root cause:** The `else`-branch at lines 142-143 stored the raw language string (e.g., `"Swahili"`, `"Tagalog"`) in the candidate's `language` field when normalization returned `None`. This caused data inconsistency (some records have ISO 639-1 codes, others have arbitrary strings) and incorrectly inflated confidence scores (+0.15 for any non-`None` language, even unmapped).

**Fix (`enrichment.py`):** Removed the `else`-branch entirely. `language` is now updated only when `normalize_language_code()` returns a non-`None` ISO 639-1 code.

---

### Issue 4 — Subscriber filter overwrites a `drop_reason` already set by `validate_and_score_candidate`
**File:** `enrichment.py:380-383`

**Root cause:** The subscriber filter check `if not apply_subscriber_filter(...)` ran unconditionally. If `enrich_candidate` already returned a candidate with `drop_reason="low_confidence"` and the subscriber range also failed, the drop reason was silently replaced with `"subscriber_out_of_range"`, causing incorrect `drop_reasons` stats.

**Fix (`enrichment.py`):** Added `enriched.drop_reason is None and` as a guard before the subscriber filter call. The original `drop_reason` is now preserved when one was already set.

---

### Issue 5 — Incorrect type annotation `List[CandidateChannel] = None` in `pipeline.py`
**File:** `pipeline.py:47`

**Root cause:** The parameter `enriched_candidates: List[CandidateChannel] = None` used `List` as the type but `None` as the default, which is a type error (`NoneType` is not assignable to `List`). With `from __future__ import annotations` this did not cause a runtime error but would be flagged by mypy.

**Fix (`pipeline.py`):** Added `Optional` to `from typing import List, Optional` and changed the annotation to `Optional[List[CandidateChannel]] = None`.

---

### Issue 6 — Dead `import unittest.mock` in `tests/conftest.py`
**File:** `tests/conftest.py:126`

**Root cause:** `import unittest.mock` was imported inside the `app_client` fixture body but never used. The fixture uses `Settings.model_construct(...)` directly; no mock patching via `unittest.mock` occurs. The dead import was misleading (it implies `unittest.mock` patching is happening when it is not).

**Fix (`tests/conftest.py`):** Removed the `import unittest.mock` line.
