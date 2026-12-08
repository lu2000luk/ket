// Ket ad spend template (22 §9.7): Microsoft Advertising daily spend by campaign into the spend source "microsoft_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template microsoft_ads
// @version 1
// @title Microsoft Ads
// @api Reporting API v13 (REST: GenerateReport/Submit, /Poll, CSV zip download)
// @secrets MICROSOFT_ADS_CLIENT_ID MICROSOFT_ADS_CLIENT_SECRET MICROSOFT_ADS_REFRESH_TOKEN MICROSOFT_ADS_DEVELOPER_TOKEN MICROSOFT_ADS_CUSTOMER_ID MICROSOFT_ADS_ACCOUNT_IDS
// @hosts login.microsoftonline.com reporting.api.bingads.microsoft.com
// @config MICROSOFT_ADS_API_BASE MICROSOFT_ADS_LOGIN_BASE AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// MICROSOFT_ADS_CLIENT_ID / _CLIENT_SECRET: your app on the Microsoft identity platform; MICROSOFT_ADS_REFRESH_TOKEN
// from its consent (scope https://ads.microsoft.com/msads.manage offline_access; Microsoft rotates it, the newest is
// kept in the source's state); MICROSOFT_ADS_DEVELOPER_TOKEN; MICROSOFT_ADS_CUSTOMER_ID; MICROSOFT_ADS_ACCOUNT_IDS
// (comma separated).
capabilities({ adSpend: "write" });

const SOURCE = "microsoft_ads";
const COLUMNS = [
  "TimePeriod",
  "AccountId",
  "CampaignId",
  "CampaignName",
  "CurrencyCode",
  "Spend",
  "Impressions",
  "Clicks",
  "Conversions",
  "Revenue",
];

/*@common*/

const dateParts = (d: string) => ({
  Year: Number(d.slice(0, 4)),
  Month: Number(d.slice(5, 7)),
  Day: Number(d.slice(8, 10)),
});

/** The first file of a zip archive (stored or deflated), found through the central directory. */
async function unzipFirst(buf: ArrayBuffer): Promise<string> {
  const v = new DataView(buf);
  let eocd = -1;
  for (let i = buf.byteLength - 22; i >= 0; i--) {
    if (v.getUint32(i, true) === 0x06054b50) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) throw new Error("the report download is not a zip archive");
  const cd = v.getUint32(eocd + 16, true);
  const method = v.getUint16(cd + 10, true);
  const size = v.getUint32(cd + 20, true);
  const local = v.getUint32(cd + 42, true);
  const start = local + 30 + v.getUint16(local + 26, true) + v.getUint16(local + 28, true);
  const data = new Uint8Array(buf, start, size);
  if (method === 0) return new TextDecoder().decode(data);
  if (method !== 8) throw new Error(`unsupported zip compression ${method}`);
  const stream = new Blob([data]).stream().pipeThrough(new DecompressionStream("deflate-raw"));
  return new Response(stream).text();
}

/** RFC 4180 CSV: quoted fields, doubled quotes, CRLF or LF. */
function parseCsv(text: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [];
  let field = "";
  let quoted = false;
  const src = text.replace(/^﻿/, "");
  for (let i = 0; i < src.length; i++) {
    const c = src[i];
    if (quoted) {
      if (c === '"' && src[i + 1] === '"') {
        field += '"';
        i++;
      } else if (c === '"') quoted = false;
      else field += c;
    } else if (c === '"') quoted = true;
    else if (c === ",") {
      row.push(field);
      field = "";
    } else if (c === "\n" || c === "\r") {
      if (c === "\r" && src[i + 1] === "\n") i++;
      row.push(field);
      if (row.some((f) => f !== "")) rows.push(row);
      row = [];
      field = "";
    } else field += c;
  }
  row.push(field);
  if (row.some((f) => f !== "")) rows.push(row);
  return rows;
}

schedules.cron("adSpend", "13 */6 * * *").run = (ctx) =>
  sync(ctx, async (state, from, to) => {
    const base = setting(
      ctx,
      "MICROSOFT_ADS_API_BASE",
      "https://reporting.api.bingads.microsoft.com",
    );
    const login = setting(ctx, "MICROSOFT_ADS_LOGIN_BASE", "https://login.microsoftonline.com");
    const access = await refreshAccess(
      state,
      `${login}/common/oauth2/v2.0/token`,
      "MICROSOFT_ADS_REFRESH_TOKEN",
      {
        client_id: await secrets.get("MICROSOFT_ADS_CLIENT_ID"),
        client_secret: await secrets.get("MICROSOFT_ADS_CLIENT_SECRET"),
        scope: "https://ads.microsoft.com/msads.manage offline_access",
      },
    );
    const accounts = ids(await secrets.get("MICROSOFT_ADS_ACCOUNT_IDS"));
    const headers = {
      Authorization: `Bearer ${access}`,
      DeveloperToken: await secrets.get("MICROSOFT_ADS_DEVELOPER_TOKEN"),
      CustomerId: await secrets.get("MICROSOFT_ADS_CUSTOMER_ID"),
      CustomerAccountId: accounts[0] ?? "",
    };

    const submitted = await getJson(`${base}/Reporting/v13/GenerateReport/Submit`, {
      method: "POST",
      headers,
      json: {
        ReportRequest: {
          Type: "CampaignPerformanceReportRequest",
          ReportName: "Ket ad spend",
          Format: "Csv",
          FormatVersion: "2.0",
          ExcludeReportHeader: true,
          ExcludeReportFooter: true,
          ExcludeColumnHeaders: false,
          ReturnOnlyCompleteData: false,
          Aggregation: "Daily",
          Columns: COLUMNS,
          Scope: { AccountIds: accounts.map(Number) },
          Time: { CustomDateRangeStart: dateParts(from), CustomDateRangeEnd: dateParts(to) },
        },
      },
    });

    let url: string | null = null;
    for (let poll = 0; ; poll++) {
      const p = await getJson(`${base}/Reporting/v13/GenerateReport/Poll`, {
        method: "POST",
        headers,
        json: { ReportRequestId: submitted.ReportRequestId },
      });
      const status = p.ReportRequestStatus?.Status;
      if (status === "Success") {
        url = p.ReportRequestStatus.ReportDownloadUrl ?? null;
        break;
      }
      if (status !== "Pending" || poll >= 60) throw new Error(`report ${status ?? "unknown"}`);
      await sleep(Math.min(backoffMs * 5, 30_000));
    }
    if (!url) return []; // Success without a URL: no data in the range

    const zip = await (await request(url)).arrayBuffer();
    const [header, ...lines] = parseCsv(await unzipFirst(zip));
    const at = Object.fromEntries(header.map((h, i) => [h, i]));
    return lines.map((l) => ({
      date: l[at.TimePeriod].slice(0, 10),
      spend: num(l[at.Spend]),
      currency: l[at.CurrencyCode] || undefined,
      platform: SOURCE,
      accountId: l[at.AccountId],
      campaignId: l[at.CampaignId],
      campaignName: l[at.CampaignName],
      impressions: num(l[at.Impressions]),
      clicks: num(l[at.Clicks]),
      platformConversions: num(l[at.Conversions]),
      platformConversionValue: num(l[at.Revenue]),
    }));
  });
