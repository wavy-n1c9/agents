# Plan: Telegram Channel Search Service

---

## 1. Task Summary

Build a FastAPI service that accepts search filters (country, language, category, subscriber range, max results) and returns up to `max_channels` high-quality, unique Telegram channel records whose existence and metadata are grounded in real web search evidence via the Gemini API. The pipeline is multi-stage: (1) discover candidate channels using Gemini with Google Search grounding, (2) deduplicate by canonical `t.me/username` link, (3) enrich and validate only promising candidates using targeted Gemini queries, (4) quality-filter the final set and return at most `max_channels` records. Production responses are clean JSON only (no quality stats). Test runs accumulate per-run metrics and save them to a timestamped `.csv` file. External dependencies including the Gemini API must be mockable so that most tests run without real API calls.

---

## 2. Files to Create or Modify

All paths are relative to `./projects/telegram_chats_search/`.

| File | Description |
|---|---|
| `main.py` | FastAPI application: `POST /search-channels` and `GET /health` endpoints, startup validation |
| `models.py` | All Pydantic models: `SearchFiltersRequest`, `ContactItem`, `ChannelRecord`, `SearchChannelsResponse`, `CandidateChannel` (internal), `PipelineStats` (dataclass), `QualityStats` (test-only), `TestScenarioResult` |
| `config.py` | `Settings` (pydantic-settings `BaseSettings`) loading from `.env`; `get_settings()` cached singleton |
| `validators.py` | Pure deterministic functions: link validation, canonical normalization, subscriber count parsing, country code mapping |
| `gemini_client.py` | `GeminiClient` class: wraps `google-generativeai` SDK, sends grounded and non-grounded prompts, tracks `gemini_call_count` and `grounded_query_count` |
| `discovery.py` | Stage 1: `build_discovery_prompt()`, `parse_channels_from_response()`, `discover_candidates()` |
| `deduplication.py` | Stage 2: `deduplicate_candidates()` — normalize links, merge duplicates, return unique list + duplicate count |
| `enrichment.py` | Stage 3: `build_enrichment_prompt()`, `parse_enrichment_response()`, `enrich_candidate()`, `enrich_candidates()`, `validate_and_score_candidate()`, `apply_subscriber_filter()` |
| `pipeline.py` | Orchestrator: `run_search_pipeline()`, `candidate_to_record()`, `compute_pipeline_stats()` |
| `tests/__init__.py` | Empty package marker |
| `tests/mock_data.py` | Reusable mock Gemini response strings and pre-built `CandidateChannel` fixtures covering happy path, duplicates, missing fields, and weak evidence |
| `tests/conftest.py` | Pytest fixtures: `MockGeminiClient`, sample `SearchFiltersRequest` objects, FastAPI `TestClient` with patched client |
| `tests/test_validators.py` | Unit tests for every function in `validators.py` |
| `tests/test_deduplication.py` | Unit tests for `deduplication.py` |
| `tests/test_pipeline.py` | Pipeline stage unit tests using `MockGeminiClient`; covers discovery, enrichment, quality filter, early stopping |
| `tests/test_api.py` | FastAPI endpoint tests via `httpx.AsyncClient`/`TestClient` with mocked pipeline |
| `tests/test_integration.py` | Real Gemini API tests, skipped unless `ENABLE_INTEGRATION_TESTS=1`; capped at `max_channels=10` |
| `run_tests.py` | Standalone script: runs all test scenarios (mostly mocked), collects `PipelineStats`, saves timestamped `.csv` |
| `requirements.txt` | Python dependencies with minimum version pins |
| `README.md` | Brief functional documentation |

---

## 3. Implementation Steps

### Step 1 — `requirements.txt`

List exactly these packages (no others):

```
fastapi>=0.110.0
uvicorn[standard]>=0.27.0
pydantic>=2.6.0
pydantic-settings>=2.2.0
google-generativeai>=0.8.0
python-dotenv>=1.0.0
pytest>=8.0.0
pytest-asyncio>=0.23.0
httpx>=0.27.0
```

No additional external libraries. All JSON parsing uses the stdlib `json` module. All regex uses the stdlib `re` module.

---

### Step 2 — `models.py`

Define the following in order. All Pydantic models use `model_config = ConfigDict(extra="forbid")` unless noted.

**`ContactItem`** (Pydantic `BaseModel`):
- `contact: str` — a validated URL
- `description: str`

**`ChannelRecord`** (Pydantic `BaseModel`) — production output per channel:
- `title: Optional[str] = None`
- `telegram_link: Optional[str] = None`
- `contacts: List[ContactItem] = []`
- `subscriber_count: Optional[int] = None`
- `country_code: Optional[str] = None`
- `description: Optional[str] = None`
- `language: Optional[str] = None`

**`SearchChannelsResponse`** (Pydantic `BaseModel`) — production API response:
- `channels: List[ChannelRecord]`
- `total_returned: int`

**`SearchFiltersRequest`** (Pydantic `BaseModel`) — API input:
- `max_channels: int` — `Field(..., ge=1, le=200)`
- `country: Optional[str] = None`
- `countries: Optional[List[str]] = None`
- `language: Optional[str] = None`
- `category: Optional[str] = None`
- `categories: Optional[List[str]] = None`
- `min_subscribers: Optional[int] = Field(default=None, ge=0)`
- `max_subscribers: Optional[int] = Field(default=None, ge=0)`
- Add a `model_validator(mode="after")` that raises `ValueError` if both `country` and `countries` are `None`.
- Add a convenience property `effective_countries: List[str]` that merges `country` and `countries` into a single deduplicated list.
- Add a convenience property `effective_categories: List[str]` that merges `category` and `categories`.

**`CandidateChannel`** (Pydantic `BaseModel`, `extra="allow"`) — internal pipeline model:
- `raw_link: str`
- `canonical_link: Optional[str] = None`
- `title: Optional[str] = None`
- `subscriber_count: Optional[int] = None`
- `country_code: Optional[str] = None`
- `description: Optional[str] = None`
- `language: Optional[str] = None`
- `raw_contacts: List[str] = []`
- `contacts: List[ContactItem] = []`
- `confidence_score: float = 0.0`
- `is_enriched: bool = False`
- `drop_reason: Optional[str] = None`

**`PipelineStats`** (Python `dataclass`, mutable, NOT a Pydantic model):
```python
@dataclass
class PipelineStats:
    requested_max_channels: int = 0
    returned_channels: int = 0
    fully_complete_channels: int = 0
    completeness_rate: float = 0.0
    grounded_query_count: int = 0
    gemini_call_count: int = 0
    dropped_candidate_count: int = 0
    duplicate_candidate_count: int = 0
    unique_channels_after_dedup: int = 0
    title_fill_rate: float = 0.0
    telegram_link_fill_rate: float = 0.0
    contacts_fill_rate: float = 0.0
    subscriber_count_fill_rate: float = 0.0
    country_code_fill_rate: float = 0.0
    description_fill_rate: float = 0.0
    language_fill_rate: float = 0.0
    average_confidence_score: float = 0.0
    drop_reasons: List[str] = field(default_factory=list)
```

**`QualityStats`** (Pydantic `BaseModel`, test-only — never returned by the production endpoint):
- Mirror all fields of `PipelineStats` as Pydantic fields.
- Include `scenario_name: str`, `test_timestamp: str`, `failure_or_drop_reason: Optional[str] = None`.

---

### Step 3 — `config.py`

```python
class Settings(BaseSettings):
    gemini_api_key: str
    gemini_model: str = "gemini-1.5-flash"
    discovery_candidate_multiplier: float = 2.5  # target_discovery = max_channels * multiplier
    min_confidence_threshold: float = 0.25        # reject candidates below this
    max_enrichment_per_run: int = 60              # hard cap on enrichment calls per pipeline run

    model_config = SettingsConfigDict(env_file=".env", env_file_encoding="utf-8")

@lru_cache(maxsize=1)
def get_settings() -> Settings:
    return Settings()
```

---

### Step 4 — `validators.py`

Implement these pure functions (no I/O, no side effects, must not mutate input):

**`TELEGRAM_USERNAME_PATTERN`**: compile `re.compile(r'^[a-zA-Z0-9_]{5,32}$')`.

**`TELEGRAM_LINK_PATTERN`**: compile `re.compile(r'(?:https?://)?(?:t\.me|telegram\.me)/([a-zA-Z0-9_]{5,32})(?:/.*)?$', re.IGNORECASE)`.

**`PRIVATE_LINK_PATTERN`**: compile `re.compile(r'(?:https?://)?(?:t\.me|telegram\.me)/(?:\+|joinchat/)', re.IGNORECASE)`.

**`URL_PATTERN`**: compile `re.compile(r'^https?://[^\s/$.?#].[^\s]*$', re.IGNORECASE)`.

**`COUNTRY_CODE_MAP: Dict[str, str]`**: a dict mapping common country names, aliases, and already-valid ISO 3166-1 alpha-2 codes to uppercase ISO alpha-2. Must include at minimum: all 249 UN-recognized country 2-letter codes mapping to themselves (uppercased), plus common English names (e.g. `"United States"→"US"`, `"Russia"→"RU"`, `"United Kingdom"→"GB"`, `"Saudi Arabia"→"SA"`, `"United Arab Emirates"→"AE"`, `"Iran"→"IR"`, and 50+ more common names). Build this as a dictionary literal — do not fetch at runtime.

**`SUBSCRIBER_MULTIPLIERS: Dict[str, int]`**: `{"K": 1_000, "M": 1_000_000, "B": 1_000_000_000}`.

```python
def validate_telegram_link(url: str) -> Optional[str]:
    """Returns canonical https://t.me/username or None."""
    if not url:
        return None
    if PRIVATE_LINK_PATTERN.search(url):
        return None
    m = TELEGRAM_LINK_PATTERN.match(url.strip())
    if not m:
        return None
    username = m.group(1).lower()
    return f"https://t.me/{username}"

def canonical_telegram_link(url: str) -> Optional[str]:
    """Same as validate_telegram_link; alias for clarity in dedup code."""
    return validate_telegram_link(url)

def validate_contact_link(url: str) -> Optional[str]:
    """Returns the URL unchanged if it is a valid https?:// link, else None.
    Must not return mailto:, tel:, or bare usernames."""
    if not url:
        return None
    url = url.strip()
    if not URL_PATTERN.match(url):
        return None
    return url

def parse_subscriber_count(value) -> Optional[int]:
    """Parse '1.2M', '500K', 1234567, '~10K', '1,234,567' etc. to int.
    Returns None if unparseable or negative."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        v = int(value)
        return v if v >= 0 else None
    s = str(value).strip().replace(",", "").replace(" ", "").replace("~", "").replace("+", "")
    if not s:
        return None
    # Check for suffix
    for suffix, multiplier in SUBSCRIBER_MULTIPLIERS.items():
        if s.upper().endswith(suffix):
            try:
                return int(float(s[:-1]) * multiplier)
            except ValueError:
                return None
    try:
        return int(float(s))
    except ValueError:
        return None

def normalize_country_code(country: Optional[str]) -> Optional[str]:
    """Map country name or code to ISO 3166-1 alpha-2 uppercase, or None."""
    if not country:
        return None
    key = country.strip()
    # Try direct uppercase lookup first (already a code)
    upper = key.upper()
    if upper in COUNTRY_CODE_MAP:
        return upper
    # Try title-case name lookup
    title = key.title()
    if title in COUNTRY_CODE_MAP:
        return COUNTRY_CODE_MAP[title]
    # Try as-is
    if key in COUNTRY_CODE_MAP:
        return COUNTRY_CODE_MAP[key]
    return None

def is_private_invite_link(url: str) -> bool:
    """True if the URL is a private t.me/joinchat/... or t.me/+... link."""
    return bool(PRIVATE_LINK_PATTERN.search(url or ""))

def is_valid_public_channel_link(url: str) -> bool:
    """True only if url is a valid, non-private t.me/username link."""
    return validate_telegram_link(url) is not None
```

---

### Step 5 — `gemini_client.py`

Implement `GeminiClient`. This class is the **only** place that imports `google.generativeai`.

```python
class GeminiClient:
    def __init__(self, api_key: str, model: str = "gemini-1.5-flash"):
        import google.generativeai as genai
        genai.configure(api_key=api_key)
        self._model_name = model
        self._genai = genai
        self._gemini_call_count: int = 0
        self._grounded_query_count: int = 0

    def search_with_grounding(self, prompt: str) -> str:
        """Call Gemini with Google Search grounding enabled.
        Increments both _gemini_call_count and _grounded_query_count.
        Returns response text. Raises on API errors (let callers handle)."""
        model = self._genai.GenerativeModel(self._model_name)
        tool = self._genai.protos.Tool(
            google_search_retrieval=self._genai.protos.GoogleSearchRetrieval()
        )
        response = model.generate_content(prompt, tools=[tool])
        self._gemini_call_count += 1
        self._grounded_query_count += 1
        return response.text

    def generate(self, prompt: str) -> str:
        """Call Gemini without grounding. Increments only _gemini_call_count."""
        model = self._genai.GenerativeModel(self._model_name)
        response = model.generate_content(prompt)
        self._gemini_call_count += 1
        return response.text

    def get_stats(self) -> dict:
        return {
            "gemini_call_count": self._gemini_call_count,
            "grounded_query_count": self._grounded_query_count,
        }

    def reset_stats(self) -> None:
        self._gemini_call_count = 0
        self._grounded_query_count = 0
```

Define an abstract base / protocol `AbstractGeminiClient` (using `typing.Protocol`) with the same public interface (`search_with_grounding`, `generate`, `get_stats`, `reset_stats`). All pipeline functions accept `AbstractGeminiClient` so `MockGeminiClient` can be substituted in tests without patching imports.

---

### Step 6 — `discovery.py`

**`build_discovery_prompt(filters: SearchFiltersRequest, target_count: int) -> str`**:

Build a structured prompt string. Include:
- Countries: joined list from `filters.effective_countries`
- Language (if provided)
- Categories (if provided, joined list from `filters.effective_categories`)
- Subscriber range hint (if min/max_subscribers provided, say "approximately X to Y subscribers")
- `target_count` as the requested number of results
- Instruction to return a **JSON array** only (no prose), where each object has keys: `title`, `telegram_link`, `subscriber_count`, `description`, `language`, `country_code`, `contacts`
- Explicit rules embedded in the prompt:
  - Only include channels with a public `t.me/username` link (no joinchat, no invite links)
  - Return `null` for any field not verifiable from web results
  - Do not invent or guess subscriber counts
  - contacts must be owner links only, each a valid URL, or omit contacts key

**`parse_channels_from_response(response_text: str) -> List[CandidateChannel]`**:

Robust JSON extraction:
1. Try `json.loads(response_text)` directly.
2. If that fails, use `re.search(r'\[[\s\S]*\]', response_text)` to extract the first JSON array substring, then `json.loads()` on it.
3. If that fails, use `re.search(r'\{[\s\S]*\}', response_text)` to find an object; if it's a single object wrap in a list.
4. If all JSON extraction fails, fall back to regex: find all `t.me/USERNAME` matches in the response text; create minimal `CandidateChannel` objects with only `raw_link` set.
5. For each parsed dict, create a `CandidateChannel`:
   - `raw_link` = value from `telegram_link` key (or extracted link)
   - `canonical_link` = `validate_telegram_link(raw_link)` — set to `None` if invalid
   - Copy `title`, `description`, `language` as strings if present and non-empty, else `None`
   - `subscriber_count` = `parse_subscriber_count(dict.get("subscriber_count"))`
   - `country_code` = `normalize_country_code(dict.get("country_code"))`
   - `raw_contacts` = list of strings from `contacts` if present and is a list, else `[]`
6. Return the list; **do not** filter out candidates with `None` canonical_link yet (dedup does that).

**`discover_candidates(client: AbstractGeminiClient, filters: SearchFiltersRequest, target_count: int, stats: PipelineStats) -> List[CandidateChannel]`**:

- Compute `num_queries = max(1, math.ceil(target_count / 20))` — cap at 5.
- For each query iteration:
  - Call `client.search_with_grounding(build_discovery_prompt(filters, min(target_count, 20)))`.
  - Parse with `parse_channels_from_response`.
  - Accumulate results into a flat list.
  - **Early stop**: if accumulated unique canonical links (ignoring `None`) already >= `target_count`, break.
- Update `stats.gemini_call_count` and `stats.grounded_query_count` from `client.get_stats()` after discovery.
- Return the accumulated list (may contain raw duplicates; dedup happens next).

---

### Step 7 — `deduplication.py`

**`deduplicate_candidates(candidates: List[CandidateChannel]) -> Tuple[List[CandidateChannel], int]`**:

- First pass: discard any candidate where `canonical_link` is `None` — these are un-parseable and counted as dropped (not as duplicates).
- Second pass: group by `canonical_link` (case-insensitive, already normalized).
- For each group with > 1 candidate, **merge** into a single record:
  - For each field (`title`, `subscriber_count`, `description`, `language`, `country_code`, `raw_contacts`), take the first non-null value across duplicates.
  - Keep `raw_link` from the first occurrence.
- Return `(deduplicated_list, num_duplicate_groups_collapsed)` where the second value counts how many extra records were merged away (i.e., `len(original) - len(deduplicated)`).

---

### Step 8 — `enrichment.py`

**`build_enrichment_prompt(candidate: CandidateChannel) -> str`**:

Build a targeted prompt asking Gemini to look up the specific channel (`candidate.canonical_link`) and return a JSON object with only the fields that are still `None` on the candidate. Always include `contacts` enrichment regardless. The prompt must:
- Specify the exact channel link
- List which fields are still unknown (to focus the search)
- Require JSON object response only
- Include the same rules about null-filling, no hallucination, owner-only contacts as valid URLs

**`parse_enrichment_response(response_text: str, candidate: CandidateChannel) -> CandidateChannel`**:

- Extract JSON object from response (same fallback strategy as `parse_channels_from_response` but for a single object).
- For each field that was `None` on the candidate and is now present in the parsed dict, update the candidate field using the same parsing functions (`parse_subscriber_count`, `normalize_country_code`, etc.).
- For contacts: parse the `contacts` list from the response; for each entry, validate `contact` field with `validate_contact_link()`; reject entries without valid URLs; skip any entry whose URL is the same as the channel's own canonical link.
- Return the updated candidate (do not mutate the input — return a new instance via `candidate.model_copy(update={...})`).

**`validate_and_score_candidate(candidate: CandidateChannel) -> CandidateChannel`**:

Apply deterministic validators and compute confidence score:
1. If `canonical_link` is `None`: set `drop_reason = "invalid_telegram_link"`, `confidence_score = 0.0`, return.
2. Re-validate `canonical_link` using `validate_telegram_link` (in case it was mutated).
3. For each contact in `raw_contacts`, run `validate_contact_link`; only keep valid ones; build final `contacts` list.
4. Compute `confidence_score`:
   - Start at 0.0
   - +0.20 for valid `canonical_link` (already guaranteed if we reach here)
   - +0.20 for non-null `title`
   - +0.20 for non-null `subscriber_count`
   - +0.15 for non-null `description`
   - +0.15 for non-null `language`
   - +0.10 for non-null `country_code`
   - Max = 1.0
5. If `confidence_score < min_confidence_threshold` (from config): set `drop_reason = "low_confidence"`.
6. Return updated candidate.

**`apply_subscriber_filter(candidate: CandidateChannel, min_sub: Optional[int], max_sub: Optional[int]) -> bool`**:

Return `True` if the candidate passes the subscriber filter:
- If `min_sub` is set and `candidate.subscriber_count` is not `None` and `< min_sub`: return `False`.
- If `max_sub` is set and `candidate.subscriber_count` is not `None` and `> max_sub`: return `False`.
- If `candidate.subscriber_count` is `None` and (`min_sub` is set or `max_sub` is set): return `True` (give benefit of doubt — unknown count is not rejected, only known-out-of-range counts are).
- Otherwise return `True`.

**`enrich_candidate(client: AbstractGeminiClient, candidate: CandidateChannel, stats: PipelineStats) -> CandidateChannel`**:

- Only call Gemini if the candidate has at least one `None` field among `{title, subscriber_count, description, language, country_code}`, or if `raw_contacts` is empty.
- If enrichment is not needed (all fields populated), set `is_enriched = True` and return directly.
- Otherwise call `client.search_with_grounding(build_enrichment_prompt(candidate))`.
- Parse response, update candidate.
- Set `is_enriched = True`.
- Return validated candidate via `validate_and_score_candidate`.

**`enrich_candidates(client: AbstractGeminiClient, candidates: List[CandidateChannel], target_count: int, filters: SearchFiltersRequest, settings: Settings, stats: PipelineStats) -> List[CandidateChannel]`**:

- Cap enrichment at `min(len(candidates), settings.max_enrichment_per_run)`.
- Maintain a `validated_count = 0` counter.
- For each candidate (in order):
  - Enrich via `enrich_candidate`.
  - Apply `validate_and_score_candidate` if not already done inside `enrich_candidate`.
  - Apply `apply_subscriber_filter`.
  - If candidate has `drop_reason`: append to `stats.drop_reasons`, increment `stats.dropped_candidate_count`, skip.
  - Otherwise increment `validated_count`.
  - **Early stop**: if `validated_count >= target_count`: break.
- Update `stats.gemini_call_count` and `stats.grounded_query_count` from `client.get_stats()`.
- Return the full list (including dropped ones, flagged with `drop_reason`).

---

### Step 9 — `pipeline.py`

**`candidate_to_record(candidate: CandidateChannel) -> ChannelRecord`**:

Map a validated `CandidateChannel` to `ChannelRecord`. Use `candidate.canonical_link` as `telegram_link`. Copy all fields. `contacts` comes from `candidate.contacts` (already validated). All fields that are `None` stay `None`.

**`compute_pipeline_stats(stats: PipelineStats, final_records: List[ChannelRecord]) -> PipelineStats`**:

After the pipeline completes, compute:
- `returned_channels = len(final_records)`
- `fully_complete_channels`: count records where all of `{title, subscriber_count, country_code, description, language}` are non-null
- `completeness_rate = fully_complete_channels / max(returned_channels, 1)`
- Field fill rates: for each of the 7 required fields, fraction of returned records that are non-null (contacts is non-null if list is non-empty, OR if it is an empty list that was explicitly populated — treat any record that has been enriched as having a "checked" contacts field; simplify: `contacts_fill_rate = number of records with len(contacts) > 0 / max(returned_channels, 1)`)
- `average_confidence_score`: mean of confidence scores of final records
- Set `stats.returned_channels`, `stats.fully_complete_channels`, etc.
- Return the mutated stats object.

**`run_search_pipeline(filters: SearchFiltersRequest, client: AbstractGeminiClient, settings: Settings, stats: PipelineStats) -> List[ChannelRecord]`**:

```
1. Set stats.requested_max_channels = filters.max_channels
2. target_discovery = int(filters.max_channels * settings.discovery_candidate_multiplier)
3. Stage 1: raw_candidates = discover_candidates(client, filters, target_discovery, stats)
4. Stage 2: unique_candidates, dup_count = deduplicate_candidates(raw_candidates)
           stats.duplicate_candidate_count = dup_count
           stats.unique_channels_after_dedup = len(unique_candidates)
           # Also count those dropped for invalid link:
           invalid_link_dropped = len(raw_candidates) - dup_count - len(unique_candidates) ... 
           # Simpler: unique_candidates only contains valid-link candidates after dedup
5. Stage 3: enriched = enrich_candidates(client, unique_candidates, filters.max_channels, filters, settings, stats)
6. Stage 4: quality filter
           passing = [c for c in enriched if c.drop_reason is None]
           passing = passing[:filters.max_channels]
7. final_records = [candidate_to_record(c) for c in passing]
8. compute_pipeline_stats(stats, final_records)
9. return final_records
```

Note: ensure `stats.dropped_candidate_count` is the total count of all candidates that had a `drop_reason` set (from both invalid links in dedup and from low-confidence in enrichment).

---

### Step 10 — `main.py`

```python
app = FastAPI(title="Telegram Channel Search Service", version="1.0.0")

@app.on_event("startup")
async def startup():
    settings = get_settings()
    if not settings.gemini_api_key:
        raise RuntimeError("GEMINI_API_KEY is not set")

@app.get("/health")
async def health():
    return {"status": "ok"}

@app.post("/search-channels", response_model=SearchChannelsResponse)
async def search_channels(request: SearchFiltersRequest):
    settings = get_settings()
    client = GeminiClient(api_key=settings.gemini_api_key, model=settings.gemini_model)
    stats = PipelineStats()
    records = run_search_pipeline(request, client, settings, stats)
    return SearchChannelsResponse(channels=records, total_returned=len(records))
```

Add a global exception handler for `Exception` that returns HTTP 500 with `{"detail": "Internal search error"}` — do not leak stack traces in production.

Add a `RequestValidationError` handler that returns HTTP 422 with validation details (FastAPI default is fine).

---

### Step 11 — `tests/mock_data.py`

Define the following constants (all as module-level variables):

**`MOCK_DISCOVERY_RESPONSE_VALID`**: a JSON array string containing 5 fictional but structurally valid channel records (non-real usernames starting with `test_`), with all fields populated. E.g. `t.me/test_news_us`, etc.

**`MOCK_DISCOVERY_RESPONSE_WITH_DUPLICATES`**: same 5 channels but with 2 duplicates at different link forms (e.g. `https://t.me/test_news_us` and `t.me/test_news_us` and `https://telegram.me/Test_News_US`).

**`MOCK_DISCOVERY_RESPONSE_MISSING_FIELDS`**: 3 channels with several null fields and one with an invalid telegram link.

**`MOCK_DISCOVERY_RESPONSE_PRIVATE_LINKS`**: 2 channels where the telegram_link is a `t.me/joinchat/...` invite link.

**`MOCK_DISCOVERY_RESPONSE_MALFORMED_JSON`**: a string that is NOT valid JSON but contains extractable `t.me/testchannel_foo` links embedded in prose.

**`MOCK_ENRICHMENT_RESPONSE_FULL`**: a JSON object with all fields filled in for a single channel.

**`MOCK_ENRICHMENT_RESPONSE_PARTIAL`**: a JSON object with 3 of 5 fields filled, rest null.

**`MOCK_ENRICHMENT_RESPONSE_INVALID_JSON`**: non-JSON text with no extractable channel info.

**`SAMPLE_CANDIDATES`**: a list of 5 pre-built `CandidateChannel` objects with `canonical_link` set, covering: 2 fully populated, 1 missing subscriber_count, 1 missing country_code and description, 1 with `raw_contacts` that include both valid and invalid URLs.

---

### Step 12 — `tests/conftest.py`

Define:

**`MockGeminiClient`** class implementing `AbstractGeminiClient`:
- Constructor takes `responses: List[str]` — a queue of response strings to return in order.
- `search_with_grounding(prompt)` pops and returns `responses[0]`, increments `_grounded_query_count` and `_gemini_call_count`.
- `generate(prompt)` pops and returns `responses[0]`, increments only `_gemini_call_count`.
- If `responses` is empty, return `"[]"` (safe empty response).
- `get_stats()` and `reset_stats()` work the same as `GeminiClient`.

Pytest fixtures:
- `sample_us_request`: `SearchFiltersRequest(max_channels=5, country="US")`
- `sample_multi_request`: `SearchFiltersRequest(max_channels=10, countries=["US", "GB"], category="news")`
- `sample_with_subs_request`: `SearchFiltersRequest(max_channels=5, country="DE", min_subscribers=1000, max_subscribers=500000)`
- `mock_client_valid`: `MockGeminiClient` loaded with `MOCK_DISCOVERY_RESPONSE_VALID` repeated several times
- `mock_client_duplicates`: loaded with `MOCK_DISCOVERY_RESPONSE_WITH_DUPLICATES`
- `app_client`: `TestClient(app)` with `GeminiClient` replaced by `MockGeminiClient` using `app.dependency_overrides` or `monkeypatch`

---

### Step 13 — `tests/test_validators.py`

Write unit tests covering every function in `validators.py`. Must include:
- `validate_telegram_link`: valid link, link with path, private joinchat link, telegram.me domain, None input, too-short username, too-long username, link with uppercase (must normalize to lowercase)
- `canonical_telegram_link`: same cases as above
- `validate_contact_link`: valid https URL, http URL, mailto link (must reject), bare username (must reject), empty string, None
- `parse_subscriber_count`: `"1.2M"`, `"500K"`, `"1,234,567"`, `"~10K"`, `1234567` (int), `0`, `-100` (must return None), `None`, `""`, `"abc"`, `"1.5B"`
- `normalize_country_code`: `"US"`, `"us"`, `"United States"`, `"Russia"`, `"GB"`, `"XQ"` (unknown, must return None), `None`, `""`
- `is_private_invite_link`: joinchat link, plus-prefix link, normal public link
- `is_valid_public_channel_link`: valid and invalid cases

---

### Step 14 — `tests/test_deduplication.py`

Tests for `deduplication.py`:
- Input with no duplicates: returned list same length, 0 duplicates reported
- Input with exact duplicate canonical links: collapsed to 1, count = 1
- Input with case-variant duplicates (`t.me/Test_Chan` vs `t.me/test_chan`): collapsed
- Input with `https://` vs bare vs `telegram.me/` variants: all collapsed to one
- Metadata merging: merged record takes title from first non-null, subscriber_count from first non-null
- Input with `canonical_link = None`: those candidates are dropped, not counted as duplicates
- Empty input: returns empty list, 0 duplicates

---

### Step 15 — `tests/test_pipeline.py`

Tests using `MockGeminiClient`:
- Discovery stage: valid response → correct number of candidates; private link response → candidates with `None` canonical_link; malformed JSON response → falls back to regex extraction
- Enrichment: candidate with all fields → skips Gemini call (0 extra calls); candidate missing fields → Gemini called once per candidate; enrichment response with invalid contacts → contacts list filtered correctly
- Quality filter: candidate below `min_confidence_threshold` → dropped; candidate with valid subscriber range → passes; candidate outside subscriber range → dropped (only if subscriber_count is known)
- Early stopping: `max_channels=3` with 10 unique candidates → enrichment stops after 3 are validated
- Full pipeline run: `MockGeminiClient` returning `MOCK_DISCOVERY_RESPONSE_VALID` then enrichment responses → returns `ChannelRecord` list with correct length
- `compute_pipeline_stats`: all-complete set → 1.0 completeness rate; mixed set → correct partial rate

---

### Step 16 — `tests/test_api.py`

Tests for `POST /search-channels` and `GET /health` using FastAPI `TestClient`:
- Health check: 200 response with `{"status": "ok"}`
- Missing required fields (no country/countries): 422 response
- `max_channels=0`: 422 response
- `max_channels=201`: 422 response
- Valid request with mocked pipeline returning 3 records: 200 response, `total_returned=3`, no `quality_stats` key in response body
- Valid request with mocked pipeline returning empty list: 200 response, `channels=[]`, `total_returned=0`
- API error (mock raises exception): 500 response with no stack trace in body

Use `monkeypatch` or dependency injection to replace `GeminiClient` with `MockGeminiClient` in all tests here.

---

### Step 17 — `tests/test_integration.py`

Skip all tests in this file unless `os.environ.get("ENABLE_INTEGRATION_TESTS") == "1"`.

Two scenarios:
1. `POST /search-channels` with `max_channels=5, country="US", category="technology"` — assert response is 200, all returned channels have valid `t.me/` links, no duplicate links in response.
2. `POST /search-channels` with `max_channels=10, countries=["BR", "AR"], language="pt"` — assert response is 200.

Mark with `pytest.mark.skipif` and `pytest.mark.integration`.

---

### Step 18 — `run_tests.py`

Standalone executable script (not a pytest file). Run with `python run_tests.py`.

**Test scenarios list** (minimum 6 scenarios, all using mock data except the last if `ENABLE_INTEGRATION_TESTS=1`):

```python
TEST_SCENARIOS = [
    {"name": "us_news_small", "filters": {"max_channels": 5, "country": "US", "category": "news"}, "mock_responses": [...]},
    {"name": "multi_country", "filters": {"max_channels": 10, "countries": ["GB", "AU"]}, "mock_responses": [...]},
    {"name": "with_sub_filter", "filters": {"max_channels": 5, "country": "DE", "min_subscribers": 5000}, "mock_responses": [...]},
    {"name": "dedup_heavy", "filters": {"max_channels": 5, "country": "RU"}, "mock_responses": [MOCK_DISCOVERY_RESPONSE_WITH_DUPLICATES, ...]},
    {"name": "weak_evidence", "filters": {"max_channels": 5, "country": "SA"}, "mock_responses": [MOCK_DISCOVERY_RESPONSE_MISSING_FIELDS, ...]},
    {"name": "empty_results", "filters": {"max_channels": 5, "country": "XX"}, "mock_responses": ["[]"]},
]
```

For each scenario:
1. Build `SearchFiltersRequest` from scenario filters.
2. Create `MockGeminiClient` with scenario mock responses.
3. Create fresh `PipelineStats`.
4. Call `run_search_pipeline(filters, client, settings, stats)`.
5. Call `compute_pipeline_stats(stats, records)`.
6. Build a flat dict of all CSV columns for this scenario row.

CSV columns (in this order):
`scenario_name`, `requested_max_channels`, `returned_channels`, `fully_complete_channels`, `completeness_rate`, `grounded_query_count`, `gemini_call_count`, `dropped_candidate_count`, `duplicate_candidate_count`, `unique_channels_after_dedup`, `title_fill_rate`, `telegram_link_fill_rate`, `contacts_fill_rate`, `subscriber_count_fill_rate`, `country_code_fill_rate`, `description_fill_rate`, `language_fill_rate`, `average_confidence_score`, `failure_or_drop_reason`

For `failure_or_drop_reason`: join `stats.drop_reasons` with `"; "` (semicolon-space).

Save to `test_results_YYYYMMDD_HHMMSS.csv` in `./projects/telegram_chats_search/` using `csv.DictWriter`.

Print a summary table to stdout after saving.

---

### Step 19 — `README.md`

Write a concise README covering: service description, endpoint (`POST /search-channels`), input parameters table, output fields table, how to run (`uvicorn main:app`), configuration (`.env` with `GEMINI_API_KEY`), and how to run tests (`pytest` and `python run_tests.py`).

---

## 4. Edge Cases to Handle

1. **`country` and `countries` both provided**: merge into a single deduplicated list via `effective_countries`; treat as OR (channels from any of those countries).
2. **`category` and `categories` both provided**: same merge logic via `effective_categories`.
3. **Neither `country` nor `countries` provided**: return HTTP 422 with clear error message (enforced by model validator).
4. **`min_subscribers > max_subscribers`**: do NOT raise a validation error — silently treat as "no subscriber filter" OR swap them. Document the chosen behavior (swap is more user-friendly).
5. **Gemini returns empty string or whitespace**: treat as empty JSON array `[]`; no crash.
6. **Gemini response is valid JSON but not an array or object**: treat as no results from that query.
7. **Gemini response contains HTML or mixed content**: JSON extraction fallback handles this; if still no JSON, use regex t.me link extraction.
8. **Private/invite telegram links** (`t.me/joinchat/...`, `t.me/+xxxx`): detected by `is_private_invite_link`, canonical_link set to `None`, candidate dropped during dedup.
9. **Telegram username too short (<5 chars) or too long (>32 chars)**: rejected by `TELEGRAM_USERNAME_PATTERN`.
10. **Subscriber count as float** (`1234567.0`): `parse_subscriber_count` must handle `int(float(...))`.
11. **Subscriber count of 0**: valid, return as `0`.
12. **Negative subscriber count**: return `None`.
13. **Country code not in `COUNTRY_CODE_MAP`**: return `None` (do not guess or truncate).
14. **Contact link pointing to the channel itself**: must be excluded from `contacts` list.
15. **Contact link is a `mailto:` or `tel:` URI**: `validate_contact_link` rejects non-`http(s)://` links.
16. **Contact link is a bare `@username` string**: must be rejected (no valid URL).
17. **`max_channels=1`**: pipeline must return at most 1 channel; early stopping fires after 1 validated record.
18. **All candidates have invalid links**: `deduplicate_candidates` returns empty list; pipeline returns empty `channels` array (200 OK, not 500).
19. **All candidates fail quality threshold**: pipeline returns fewer than `max_channels` — this is acceptable per spec.
20. **Gemini API raises an exception** (network error, quota exceeded, invalid key): caught in `main.py` global handler, returned as HTTP 500 with generic message.
21. **Duplicate canonical links from enrichment** (e.g., two discovery queries return same channel): deduplication step handles; merging takes first non-null values.
22. **Channel with multiple owner contacts**: each must be a separate dict in `contacts` list.
23. **Contact link is the same URL repeated twice in Gemini response**: deduplicate contacts within a single record.
24. **`max_channels=200` (maximum)**:  `max_enrichment_per_run` cap (60) and early stopping prevent runaway API usage.
25. **Language field returned as full name** (e.g., `"English"` instead of `"en"`): the enrichment prompt requests ISO 639-1 codes; if a full name is returned, attempt a best-effort mapping or return `None`. Include a `LANGUAGE_NAME_MAP: Dict[str, str]` in `validators.py` for the 20 most common languages.
26. **Empty string fields in Gemini response**: treat empty strings as `None` during parsing.
27. **JSON extraction finds nested JSON** (e.g., contacts array inside the main array): `json.JSONDecoder().raw_decode()` from the first `[` ensures correct nesting handling; alternatively use simple heuristic of outermost `[...]`.
28. **`run_tests.py` called when `.env` is missing or `GEMINI_API_KEY` is not set**: mock scenarios must work regardless since they don't use real Gemini; catch `ValidationError` from settings and warn, then skip integration scenarios.

---

## 5. Review Checklist

### Security
- [ ] `GEMINI_API_KEY` is loaded from `.env` / environment variable only — never hardcoded, never logged, never returned in API responses.
- [ ] Stack traces are not returned in production HTTP responses (500 handler returns generic message).
- [ ] No external input is used in shell commands or file paths.
- [ ] Pydantic models use `extra="forbid"` where appropriate to prevent injection via unexpected fields.

### Logic Correctness
- [ ] `effective_countries` and `effective_categories` correctly merge both singular and plural input fields without duplicates.
- [ ] `canonical_telegram_link` normalizes all valid link formats to the same output (verify `t.me/X`, `https://t.me/X`, `https://telegram.me/X`, `t.me/X/` with trailing slash, and uppercase variants all produce `https://t.me/x`).
- [ ] Deduplication correctly merges metadata (no data loss from the non-canonical duplicate).
- [ ] `validate_and_score_candidate` confidence score arithmetic is correct and cannot exceed 1.0.
- [ ] `apply_subscriber_filter` returns `True` (not `False`) for candidates with `null` subscriber_count when a filter is specified.
- [ ] Early stopping in `enrich_candidates` counts only passing (non-dropped) candidates toward `target_count`.
- [ ] `compute_pipeline_stats` produces `fully_complete_channels` count and `completeness_rate` consistent with the actual `final_records` list.
- [ ] Production `SearchChannelsResponse` has absolutely no `quality_stats` or `PipelineStats` field — verify the Pydantic model definition.
- [ ] `contacts` for a record is always a list (possibly empty) — never `null` / `None`.
- [ ] `parse_subscriber_count("1.2M")` returns `1200000`, not `1` or `None`.

### Quality / Hallucination Prevention
- [ ] Discovery prompt explicitly instructs Gemini to return `null` for unverifiable fields.
- [ ] Enrichment prompt explicitly instructs Gemini not to invent or guess.
- [ ] No field is normalized away from `None` to a guessed value after Gemini returns `null`.
- [ ] Contact links that fail `validate_contact_link` are discarded, not repaired.

### Efficiency
- [ ] Number of Gemini grounded calls is bounded by `num_queries` (discovery) + `max_enrichment_per_run` (enrichment) — not unbounded.
- [ ] Early stopping fires correctly in both discovery and enrichment loops.
- [ ] `enrich_candidate` skips Gemini call when all fields are already populated.

### Testing
- [ ] All tests in `test_validators.py`, `test_deduplication.py`, `test_pipeline.py`, `test_api.py` pass without any real Gemini calls.
- [ ] Integration tests are correctly skipped when `ENABLE_INTEGRATION_TESTS != "1"`.
- [ ] `run_tests.py` produces a `.csv` file with all required columns.
- [ ] CSV `failure_or_drop_reason` field is populated for scenarios where candidates are dropped.
- [ ] `MockGeminiClient` correctly counts `grounded_query_count` and `gemini_call_count`.
- [ ] `test_api.py` verifies that `quality_stats` key is absent from production responses.

### Completeness
- [ ] All 7 required output fields are present on every `ChannelRecord` (as nullable fields).
- [ ] `contacts` is always a list, even when empty.
- [ ] All CSV columns from the spec are present in the output file.
- [ ] `README.md` covers all required topics.
- [ ] `requirements.txt` includes all needed packages.

---

## 6. Test Scenarios

### Happy Path

1. **Single country, small batch**: Request `max_channels=5, country="US", category="news"`. Mock discovery returns 8 channels, all with valid `t.me/` links and populated fields. Expect 5 channels returned, completeness >= 80%, no duplicates.

2. **Multi-country, no category**: Request `max_channels=10, countries=["GB", "AU"]`. Mock returns 12 channels across both countries. Expect up to 10 returned, all unique, `country_code` is `"GB"` or `"AU"`.

3. **With subscriber range filter**: Request `max_channels=5, country="DE", min_subscribers=1000, max_subscribers=50000`. Mock returns channels with subscriber counts 500, 5000, 25000, 100000, 3000. Channels with 500 and 100000 are filtered out. Expect 3 channels returned.

4. **Language filter**: Request `max_channels=5, country="BR", language="pt"`. Mock returns channels, all with `language="pt"`. Expect all 5 returned with language field populated.

### Deduplication

5. **Exact link duplicates**: Discovery returns the same `t.me/testchan` in three different formats (`https://t.me/testchan`, `t.me/testchan`, `https://telegram.me/testchan`). Expect exactly 1 channel in the final output, `duplicate_candidate_count=2`.

6. **Case-variant duplicates**: `t.me/TestChannel` and `t.me/testchannel`. Expect merged into 1 record; metadata from both merged (first non-null wins).

7. **Duplicate from different queries**: Two discovery queries both return `t.me/samenews`. Expect 1 final record, not 2.

### Edge Cases

8. **Private invite links**: Mock response includes `t.me/joinchat/AAABBB123` and `t.me/+AbCdEfGh`. These should be dropped during dedup (invalid canonical link). `dropped_candidate_count` reflects these.

9. **Malformed JSON response**: Discovery returns non-JSON text with two embedded `t.me/somebot` and `t.me/testchan` links. Expect regex fallback extracts 2 minimal candidates.

10. **All fields null except telegram_link**: Enrichment fails to fill any fields (mock returns `{}`). Confidence score = 0.20 (only link is present). If `min_confidence_threshold=0.25`, these are dropped.

11. **Contact validation**: Enrichment returns contacts list: `[{"contact": "https://twitter.com/owner", "description": "Twitter"}, {"contact": "@owner_tg", "description": "Telegram"}, {"contact": "mailto:owner@email.com", "description": "Email"}]`. Only the `https://twitter.com/owner` entry should survive.

12. **Contact is the channel itself**: Enrichment returns `{"contact": "https://t.me/testchan", "description": "The channel"}`. This must be excluded from contacts list.

13. **Empty results**: Discovery returns `"[]"`. Pipeline returns `channels=[], total_returned=0`. HTTP 200.

14. **`max_channels=1`**: Enrichment stops after the first passing candidate. `gemini_call_count` for enrichment = 1.

### Failure / Rejection

15. **Missing country and countries**: `POST /search-channels` with `{"max_channels": 5}` only. Expect HTTP 422.

16. **`max_channels=0`**: HTTP 422.

17. **`max_channels=201`**: HTTP 422.

18. **All candidates fail confidence threshold**: Mock discovery returns 5 channels; mock enrichment returns empty JSON for all. All dropped. Response: `channels=[]`.

19. **Gemini API exception**: Mock client raises `RuntimeError("quota exceeded")`. Expect HTTP 500, response body has `"detail"` key but no stack trace.

### CSV Generation

20. **`run_tests.py` produces valid CSV**: Run all mock scenarios. Verify the `.csv` file exists, has the correct header row, has one data row per scenario, and all numeric columns are parseable as float or int.

21. **`completeness_rate` accuracy**: In a scenario where 4 of 5 returned channels are fully complete, verify `completeness_rate=0.8` and `fully_complete_channels=4`.

22. **`grounded_query_count` tracking**: In a scenario with 1 discovery query and 3 enrichment queries, verify `grounded_query_count=4`.
