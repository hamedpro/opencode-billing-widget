# OpenCode Billing Widget

Today's **ArvanCloud AIaaS** spending and the money left, always in your macOS menu bar.

The menu bar shows two compact numbers:

```
293K · 352K
```

**Today's spend in Toman** · **wallet balance in thousands, rounded to the nearest K Toman** (e.g. `452K`).

Click it for the full picture: a **From / To date range picker** (default: today), the spend and tokens for that range, this month's budget, the exact wallet balance, and a per-model token breakdown (input, output, cache) for the selected range.

![Dropdown preview](docs/preview.png)

## What it reads

Spending is **Arvan's reported spend** for the AIaaS access user `opencode`, not a token × price guess:

| Number | Source |
| --- | --- |
| Selected range | For every calendar month the range touches, Arvan's reported spend for that access user (`GET …/access-users/{user}/usage?period=YYYYMM` → `spendMicroIRR / 1e6` IRR). A **whole month** (or the whole current month to date) is exact. A **partial month** is that month's reported spend × the share of the month's OpenCode token cost that falls inside the range. |
| Today (menu bar) | Today's share of the current month's reported spend, weighted the same way. The menu bar always tracks today, whichever range is selected in the dropdown. |
| Money left | `GET /resid/v1/wallets/me` → `totalBalance` (IRR), shown as Toman (`÷ 10`). The menu bar shows it in thousands, rounded to the nearest K Toman (e.g. `452K`); the dropdown shows the exact amount. |
| Token breakdown | `~/.local/share/opencode/opencode.db`, table `session_message`, assistant messages (`tokens.input`, `output`, `cache.read`, `cache.write`, `model.id`) whose timestamp falls in the selected range. Opened read-only. |
| Model prices | `GET /ai/v1/models`, limited to the models the access user may call, cached for 6 hours in `~/Library/Application Support/OpenCodeBillingWidget/prices.json` and reused if the catalogue is unreachable. Used only as weights for partial months. |

A few details that matter:

- **Range picker:** two date fields (From / To), day granularity, both inclusive, default **today → today**. **Today** in the card header resets to today and keeps following the calendar day. Future days are clamped to today; From is never after To; the picker allows at most 60 months back.
- **Timezone:** all day and month boundaries use `Asia/Tehran`.
- **Whole vs partial months:** Arvan's per-user usage endpoint only reports monthly spend and its metrics endpoint only retains ~24 hours, so an arbitrary date range cannot be read directly. Whole months use the reported spend as-is (no local records needed). Partial months are a share of that exact reported figure: `monthSpend × rangeTokenCost / monthTokenCost`, clamped to `0...monthSpend`. A partial month with no local token cost contributes 0 and the total is shown with `≈` when any month is allocated.
- **Example:** 20 Jan 2025 → 20 Dec 2026 covers 24 months. Nov 2025 … Nov 2026 are whole months (exact reported spend, zero if Arvan reports zero), Jan 2025 and Dec 2026 are partial.
- **Other providers are ignored:** OpenCode records whose model has no Arvan price for this access user (or belongs to another gateway) are excluded from both the breakdown and the spend weighting.
- **No OpenCode records:** whole months still show Arvan's reported spend correctly; partial months and today stay at 0.

## Setup

You need macOS 14+, Command Line Tools (Swift compiler), `curl`, and an ArvanCloud account with the AIaaS gateway and access user you want to watch.

### 1. Create a least-privilege machine user

In the Arvan panel: **Settings → IAM → Machine users → Create machine user**.

- Name: `opencode-meter` (display name and description are free-form).
- Roles: **AIaaS viewer** (`aiaas.viewer`) and **Billing reporter** (`billing.reporter`). These are the narrowest predefined roles that can read AIaaS usage and the wallet. Arvan has no separate read-only AIaaS role beyond `aiaas.viewer`; the machine user gets no write permissions.
- Create an API key for that machine user. It looks like `apikey <uuid>`.

The widget only calls read endpoints: `GET /resid/v1/wallets/me`, `GET /ai/v1/domains`, `GET /ai/v1/domains/{id}/access-management/users`, `…/users/{id}/usage`, and `GET /ai/v1/models`.

### 2. Configure

```bash
git clone https://github.com/hamedpro/opencode-billing-widget.git
cd opencode-billing-widget
cp .env.example .env
$EDITOR .env          # paste ARVAN_API_KEY, check the access user name
chmod 600 .env
```

`.env` keys:

| Key | Meaning | Default |
| --- | --- | --- |
| `ARVAN_API_KEY` | Machine-user key, `apikey <uuid>` (a bare UUID is also accepted) | required |
| `ARVAN_ACCESS_USER_NAME` | AIaaS access-management user to report on (the `opencode` key/user, not the gateway name) | `opencode` |
| `ARVAN_DOMAIN_NAME` | AIaaS domain (gateway) that owns the access user | `personal` |
| `OPENCODE_DB_PATH` | OpenCode SQLite database | `~/.local/share/opencode/opencode.db` |

`.env` is gitignored. The app looks for config in this order: `OCBW_ENV_FILE`, `~/Library/Application Support/OpenCodeBillingWidget/.env` (the installed copy), `./.env` (repo checkout). Real environment variables win over file values.

### 3. Install and run

```bash
./scripts/install.sh
```

This builds `OpenCodeBillingWidget.app` with `swiftc`, signs it with a local `OpenCodeBillingWidget Local Signing` certificate, copies `.env` to `~/Library/Application Support/OpenCodeBillingWidget/.env` (`chmod 600`), installs to `/Applications`, and opens it. There is no Dock icon; quit from the dropdown or with `pkill -x OpenCodeBillingWidget`.

## Refresh and rate limits

- Refreshes every **20 seconds**: wallet + current-month usage (the domain/user lookup and model prices are cached).
- Picking a new range refreshes immediately. Months the range touches other than the current month are fetched from Arvan once and cached in memory for the rest of the process (a 24-month range is 24 small read-only calls the first time); the current month is always re-fetched.
- On failure the dropdown keeps the last good data, shows the error, and retries with exponential backoff: 20s → 40s → 80s → … capped at 300s. HTTP 429/503 `Retry-After` is honoured up to the same cap. Backoff resets after a successful refresh.
- Model prices refresh every 6 hours; stale prices are kept if the catalogue call fails.
- The refresh button (↻) in the dropdown triggers an immediate refresh.

## Build, test, diagnose

The scripts compile with `swiftc` directly (no `Package.swift`, no Rust needed).

```bash
./scripts/test.sh          # pure-logic + SQLite tests (154 checks)
./scripts/build-app.sh     # .build/OpenCodeBillingWidget.app (signed)
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --snapshot
```

`--snapshot` performs one live refresh and prints the menu bar title, today, the selected range (per month: reported vs allocated spend), the current month, balance, tokens and per-model breakdown without opening any UI. Useful for checking a new key or a different access user. `--from YYYY-MM-DD` / `--to YYYY-MM-DD` (Tehran calendar days, inclusive) select a range for the diagnostic:

```bash
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --snapshot --from 2025-01-20 --to 2026-12-20
```

Developer aids:

```bash
# Render the dropdown offscreen to a PNG (no screen recording permission needed)
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --render-preview /tmp/preview.png
# Render with a specific range
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --render-preview /tmp/preview.png --from 2026-12-01 --to 2026-12-31
# Open the dropdown automatically after the first refresh
open -n -a /Applications/OpenCodeBillingWidget.app --args --preview
```

## Layout

```
Sources/OpenCodeBillingWidget/
  App.swift            @main, app delegate, refresh loop, CLI modes
  MenuBar.swift        NSStatusItem title + tooltip
  BillingPopover.swift popover, range picker, cards, breakdown table, progress bar
  BillingService.swift refresh pipeline, month cache, price cache, backoff, target lookup
  ArvanClient.swift    read-only ArvanCloud API client + payloads
  Billing.swift        day ranges, token aggregation, spend allocation, formatting
  OpenCodeUsage.swift  read-only SQLite reader for OpenCode's database
  Config.swift         .env lookup and parsing
Tests/run.swift        unit tests
scripts/               build-app.sh, install.sh, test.sh, ensure-signing-identity.sh
Resources/Info.plist
```

## Notes

- The app is self-contained (AppKit, Foundation, SQLite); there is no background daemon and no network access besides `napi.arvancloud.ir`.
- The wallet balance is the account-wide Arvan wallet, not the AIaaS budget. The current month's budget (`budgetIRR`), when the access user has one, is shown as a progress bar in the dropdown.
- Arvan's reported monthly spend is authoritative. If Arvan changes the API response shape, the widget surfaces the error in the dropdown instead of guessing.

## License

Apache-2.0. See [LICENSE](LICENSE).
