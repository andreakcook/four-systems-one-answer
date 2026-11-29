"""Write the static results page from the live database.

    python scripts/export_results.py

Reads the agreed numbers, the reconciliation, the exception log and the latest load run, and writes
results/index.html plus results/results.json. The page is a snapshot: it never connects to the
database, so it can be published on GitHub Pages without exposing a server.
Screenshots for the README: open results/index.html?only=<section-id> (see scripts/screenshots.sh).
"""

from __future__ import annotations

import html
import json
import sys
from datetime import date, datetime, timezone
from decimal import Decimal
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from fsoa.db import connect, query  # noqa: E402
from fsoa.load import DEFAULT_PERIOD  # noqa: E402

OUT_DIR = ROOT / "results"
STREAM_LABEL = {"DUES": "Membership dues", "GIFTS": "Gifts", "PROGRAMS": "Program fees"}
TYPE_LABEL = {
    "MISCODED_SEGMENT": "Coded to the wrong branch",
    "AMOUNT_VARIANCE": "Amounts differ",
    "SOURCE_ONLY": "Only in the source system",
    "LEDGER_ONLY": "Only in the ledger",
    "UNKNOWN_MEMBER": "Person not in membership",
    "REJECTED_ROW": "Record not loaded",
}


def fetch(period: date) -> dict[str, Any]:
    with connect() as connection:
        run = query(connection, "SELECT TOP (1) * FROM recon.recon_run WHERE period_start = %s ORDER BY recon_run_id DESC", (period,))
        if not run:
            raise SystemExit("No reconciliation run for that month. Run `python -m fsoa.load` first.")
        run = run[0]
        return {
            "period": period,
            "recon_run": run,
            "load_run": query(connection, "SELECT * FROM etl.load_run WHERE load_run_id = %s", (run["load_run_id"],))[0],
            "steps": query(connection, "SELECT step_name, rows_staged, rows_inserted, rows_updated, rows_rejected FROM etl.load_step "
                                       "WHERE load_run_id = %s ORDER BY load_step_id", (run["load_run_id"],)),
            "agreed": query(connection, "SELECT * FROM recon.v_agreed_numbers WHERE period_start = %s ORDER BY stream", (period,)),
            "segments": query(connection, "SELECT * FROM recon.tvf_reconciliation(%s) ORDER BY stream, segment", (period,)),
            "exceptions": query(connection, "SELECT * FROM recon.v_open_exceptions WHERE recon_run_id = %s "
                                            "ORDER BY sort_order, stream, segment, record_key", (run["recon_run_id"],)),
            "segment_names": {r["code"]: r["name"] for r in query(connection,
                "SELECT code = branch_code, name = REPLACE(branch_name, N'Riverbend ', N'') FROM core.branch "
                "UNION ALL SELECT fund_code, fund_name FROM core.fund")},
            "engine": query(connection, "SELECT edition = CAST(SERVERPROPERTY('Edition') AS NVARCHAR(100)), "
                                        "version = CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(50))")[0],
        }


def money(value: Decimal | None) -> str:
    if value is None:
        return ""
    sign = "-" if value < 0 else ""
    return f"{sign}${abs(value):,.2f}"


def esc(value: Any) -> str:
    return html.escape("" if value is None else str(value))


def render(data: dict[str, Any]) -> str:
    period: date = data["period"]
    run = data["recon_run"]
    captured = run["run_at"].strftime("%B %-d, %Y")

    cards = []
    def card_status(row: dict[str, Any]) -> str:
        unmatched = row["segments"] - row["segments_matched"]
        if not unmatched:
            return f"All {row['segments']} agree"
        if row["net_difference"] == 0:
            entries = max(1, unmatched // 2)  # a miscoded entry shows up in two segments, equal and opposite
            return f"Total agrees; {entries} {'entry is' if entries == 1 else 'entries are'} coded to the wrong branch or fund"
        return f"{row['segments_matched']} of {row['segments']} agree; {money(row['net_difference'])} to explain"

    for row in data["agreed"]:
        matched = row["segments_matched"] == row["segments"]
        cards.append(f"""
        <div class="card">
          <div class="label">{esc(STREAM_LABEL[row['stream']])}</div>
          <div class="agreed">{money(row['agreed_amount'])}</div>
          <div class="sub">{esc(row['source_system'])} shows {money(row['source_amount'])}</div>
          <div class="status {'ok' if matched else 'gap'}">{card_status(row)}</div>
        </div>""")

    seg_rows = []
    for s in data["segments"]:
        status_class = "ok" if s["status"] == "MATCHED" else "gap"
        seg_rows.append(
            f"<tr><td>{esc(STREAM_LABEL[s['stream']])}</td><td>{esc(data['segment_names'].get(s['segment'], s['segment']))}</td>"
            f"<td class='num'>{money(s['source_amount'])}</td><td class='num'>{money(s['ledger_amount'])}</td>"
            f"<td class='num {status_class}'>{money(s['variance']) if s['variance'] else '0.00'}</td>"
            f"<td><span class='pill {status_class}'>{esc(s['status'].replace('_', ' ').title())}</span></td></tr>")

    exc_rows = []
    for e in data["exceptions"]:
        exc_rows.append(
            f"<tr><td><span class='pill gap'>{esc(TYPE_LABEL[e['exception_type']])}</span></td>"
            f"<td>{esc(e['detail'])}</td><td>{esc(e['owner_role'])}</td><td class='step'>{esc(e['next_step'])}</td></tr>")

    step_rows = "".join(
        f"<tr><td>{esc(s['step_name'].title())}</td><td class='num'>{s['rows_staged']:,}</td><td class='num'>{s['rows_inserted']:,}</td>"
        f"<td class='num'>{s['rows_updated']:,}</td><td class='num'>{s['rows_rejected']:,}</td></tr>" for s in data["steps"])

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Four Systems, One Answer</title>
<meta name="description" content="Reconciliation results from a real Azure SQL run on fictional sample data.">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Cormorant+Garamond:ital,wght@0,500;1,500&family=Sora:wght@600&family=DM+Sans:wght@400;500;700&display=swap" rel="stylesheet">
<style>
  :root {{ --navy:#16304A; --teal:#22C0B2; --teal-text:#0D7A72; --coral:#FD6846; --cream:#FAF8F4; --sand:#F2EEE7;
          --body:#33475B; --muted:#6B7893; --line:#E3E6EC; --gap:#B3372B; }}
  * {{ box-sizing:border-box; }}
  body {{ margin:0; background:var(--cream); color:var(--body); font:15px/1.55 "DM Sans",sans-serif; }}
  main {{ max-width:1120px; margin:0 auto; padding:40px 16px 64px; }}
  .eyebrow {{ font:600 12px "Sora",sans-serif; letter-spacing:.14em; text-transform:uppercase; color:var(--teal-text); }}
  h1 {{ font:500 44px/1.1 "Cormorant Garamond",serif; color:var(--navy); margin:8px 0 12px; }}
  h2 {{ font:500 28px/1.2 "Cormorant Garamond",serif; color:var(--navy); margin:0 0 4px; }}
  .lede {{ font-size:17px; max-width:760px; }}
  .beats {{ display:grid; grid-template-columns:repeat(3,1fr); gap:16px; margin:28px 0 8px; }}
  .beat {{ background:#fff; border-top:3px solid var(--teal); padding:16px 18px; border-radius:4px; }}
  .beat b {{ display:block; font:600 11px "Sora",sans-serif; letter-spacing:.12em; text-transform:uppercase; color:var(--navy); margin-bottom:6px; }}
  section {{ background:#fff; border:1px solid var(--line); border-radius:6px; padding:24px; margin-top:24px; }}
  .note {{ color:var(--muted); font-size:13px; margin:0 0 16px; }}
  .cards {{ display:grid; grid-template-columns:repeat(3,1fr); gap:16px; }}
  .card {{ background:var(--sand); border-radius:6px; padding:18px; }}
  .card .label {{ font:600 11px "Sora",sans-serif; letter-spacing:.12em; text-transform:uppercase; color:var(--navy); }}
  .card .agreed {{ font:500 36px "Cormorant Garamond",serif; color:var(--navy); margin:4px 0; }}
  .card .sub {{ font-size:13px; color:var(--muted); }}
  .status {{ margin-top:10px; font-weight:500; font-size:14px; }}
  .ok {{ color:var(--teal-text); }} .gap {{ color:var(--gap); }}
  .table-wrap {{ overflow-x:auto; }}
  table {{ width:100%; border-collapse:collapse; font-size:14px; }}
  th {{ text-align:left; font:600 11px "Sora",sans-serif; letter-spacing:.1em; text-transform:uppercase; color:var(--navy);
        border-bottom:2px solid var(--navy); padding:8px 10px; white-space:nowrap; }}
  td {{ border-bottom:1px solid var(--line); padding:9px 10px; vertical-align:top; }}
  td.num, th.num {{ text-align:right; font-variant-numeric:tabular-nums; white-space:nowrap; }}
  td.step {{ color:var(--muted); font-size:13px; }}
  .pill {{ display:inline-block; font-size:12px; font-weight:500; padding:2px 9px; border-radius:999px; white-space:nowrap;
           background:var(--sand); }}
  .pill.ok {{ background:#E6F6F4; }} .pill.gap {{ background:#FBEDEB; }}
  .meta {{ display:flex; flex-wrap:wrap; gap:8px 24px; font-size:13px; color:var(--muted); margin-top:28px; }}
  .meta b {{ color:var(--navy); font-weight:500; }}
  footer {{ margin-top:32px; font-size:13px; color:var(--muted); border-top:1px solid var(--line); padding-top:16px; }}
  footer i {{ color:var(--coral); font-style:normal; }}
  a {{ color:var(--teal-text); }}
  @media (max-width:760px) {{ .beats, .cards {{ grid-template-columns:1fr; }} h1 {{ font-size:34px; }} }}
  body.shot main {{ padding:16px; }} body.shot section {{ margin-top:0; }}
</style>
</head>
<body>
<main>
  <div id="intro">
    <div class="eyebrow">Getting data ready · Reconciliation results</div>
    <h1>Four systems, one answer</h1>
    <p class="lede">Finance has one number, programs has another, and the board asks which one is right.
    This page is the output of one real run on Azure SQL Database: four systems loaded into one database by
    T-SQL stored procedures, then checked against the ledger.</p>
    <div class="beats">
      <div class="beat"><b>The pain</b>Membership, donations, finance and programs each keep honest numbers that never quite match, so every month starts with an argument about the report.</div>
      <div class="beat"><b>The question</b>"Right now, when the board asks what you earned last month, whose number do you give, and how do you square it with the others?"</div>
      <div class="beat"><b>The answer</b>One agreed number per revenue stream, and a list of exactly where the systems disagree, each with an owner, so someone fixes the cause instead of the report.</div>
    </div>
  </div>

  <section id="agreed">
    <h2>The agreed numbers, {period:%B %Y}</h2>
    <p class="note">Leaders agreed one definition first: the ledger is the book of record, and every operating system has to bridge to it.</p>
    <div class="cards">{''.join(cards)}</div>
  </section>

  <section id="recon">
    <h2>Where each system stands</h2>
    <p class="note">Each revenue stream, split the way finance books it: dues and program fees by branch, gifts by fund. Difference is source minus ledger.</p>
    <div class="table-wrap"><table>
      <thead><tr><th>Stream</th><th>Branch or fund</th><th class="num">Source system</th><th class="num">Ledger</th><th class="num">Difference</th><th>Status</th></tr></thead>
      <tbody>{''.join(seg_rows)}</tbody>
    </table></div>
  </section>

  <section id="exceptions">
    <h2>The exception log: {len(data['exceptions'])} items, each with an owner</h2>
    <p class="note">Written by <code>recon.usp_run_reconciliation</code>. Nothing here is adjusted in a report; each item points at the record to fix.</p>
    <div class="table-wrap"><table>
      <thead><tr><th>Type</th><th>What the check found</th><th>Owner</th><th>Next step</th></tr></thead>
      <tbody>{''.join(exc_rows)}</tbody>
    </table></div>
  </section>

  <section id="load">
    <h2>The load that produced it</h2>
    <p class="note">One transaction around all four systems: they land together or not at all. Rejected rows are logged with the raw record and a reason.</p>
    <div class="table-wrap"><table>
      <thead><tr><th>Step</th><th class="num">Staged</th><th class="num">Inserted</th><th class="num">Updated</th><th class="num">Rejected</th></tr></thead>
      <tbody>{step_rows}</tbody>
    </table></div>
  </section>

  <div class="meta">
    <span><b>Captured</b> {esc(captured)} from Azure SQL Database ({esc(data['engine']['edition'])}, {esc(data['engine']['version'])})</span>
    <span><b>Load run</b> {data['load_run']['load_run_id']}, {esc(data['load_run']['status'].lower())}</span>
    <span><b>Reconciliation run</b> {run['recon_run_id']}</span>
  </div>

  <footer>
    <p>This is a snapshot, not a live connection. A public link to the database would cost money and expose a server,
    so the page is generated from a real run and published as static files. Run it yourself from the repository.</p>
    <p>Fictional organization (Riverbend Community Association) and synthetic data. <i>●</i> Andrea K. Cook ·
    <a href="https://github.com/andreakcook/four-systems-one-answer">Repository</a> ·
    <a href="https://andreakcook.github.io">More builds</a></p>
  </footer>
</main>
<script>
  // ?only=recon shows one section on its own, for README screenshots.
  const only = new URLSearchParams(location.search).get("only");
  if (only) {{
    document.body.classList.add("shot");
    document.querySelectorAll("main > div, main > section, footer").forEach(el => {{ if (el.id !== only) el.style.display = "none"; }});
  }}
</script>
</body>
</html>
"""


def to_json(value: Any) -> Any:
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, (date, datetime)):
        return value.isoformat()
    raise TypeError(type(value))


def main() -> int:
    data = fetch(DEFAULT_PERIOD)
    OUT_DIR.mkdir(exist_ok=True)
    (OUT_DIR / "index.html").write_text(render(data), encoding="utf-8")
    exported = {k: data[k] for k in ("period", "recon_run", "load_run", "steps", "agreed", "segments", "exceptions")}
    exported["recon_run"] = {k: v for k, v in data["recon_run"].items() if k != "run_by"}  # no sign-in names in public files
    exported["exported_at"] = datetime.now(timezone.utc)
    (OUT_DIR / "results.json").write_text(json.dumps(exported, default=to_json, indent=1), encoding="utf-8")
    print(f"Wrote results/index.html ({len(data['exceptions'])} exceptions, {len(data['segments'])} segments)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
