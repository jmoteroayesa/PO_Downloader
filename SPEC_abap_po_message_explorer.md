# SPEC: SAP PO Message Explorer in ABAP

Status: DRAFT. Items marked `TODO` or `[ ]` are for the author to complete.
Reference implementation: `sap_po_download.py` (CLI) and `po_explorer.py` / `app.py` (Streamlit UI) in this repo.
WSDLs: `wsdl/AdapterMessageMonitoring*.xml`.

## 1. Goal and context
- Report/transaction in ECC that finds SAP PO messages by ICO and time range, optionally filters them by payload content, and saves the matching payloads as XML files.
- Users: business analysts and ABAP developers (some non-technical). Everyone already has ECC access.
- Target: SAP_BASIS 7.50 (ABAP 7.5, no newer syntax or classes than 7.50 provides).
- PO: 7.50, QA system (anonymized test data). TODO: PO host/port, network path from ECC.
- The Python version must keep working; the ABAP version is an alternative.

## 2. Functional requirements
1. Mandatory inputs: ICO name, start date/time, end date/time. Optional: content search text, max messages (default 100). 
2. ICO list: loaded with `getIntegrationFlows`, mapping name -> ID. TODO: F4 help / searchable list.
3. Metadata filter first (`getMessageList`: ICO ID + time range, `maxMessages`).
4. Content search is local: for each candidate message, fetch the first logged payload version only (`getLoggedMessageBytes`), one at a time, and do a case-insensitive literal match. Blank text = include all candidates, no payload filtering.
5. Do NOT use SAP User-Defined Search (needs predefined XPath indexing; impractical for 200+ scenarios).
6. Only matching messages are saved or shown. Nonmatching payloads are discarded.
7. Only the first logged version is searched. State this clearly on the screen: content present only in later versions will not be found.
8. No automatic pagination: if the result reaches the cap, stop and tell the user to narrow the range or raise the cap. Never treat a truncated result as complete.
9. A per-message failure is reported and does not stop the rest.
10. Progress indication (SAPGUI progress) and a way to cancel. TODO: decide how (e.g. PROGRESS_INDICATOR plus a check between messages).
11. Optional / nice to have: preview, CSV/ALV list of results.

## 3. PO web service (AdapterMessageMonitoring)
Endpoint: `https://<host>:<port>/AdapterMessageMonitoring/ssl?style=document` (TODO confirm). Basic auth. SOAP 1.1, `SOAPAction: ""`.
Namespaces: operation `urn:AdapterMessageMonitoringVi`, data `urn:com.sap.aii.mdt.server.adapterframework.ws`, Java `urn:java/lang`.

| Operation | Purpose | Key input | Key output |
|---|---|---|---|
| `getIntegrationFlows` | ICO name -> ID | `language=en` | `IntegrationFlow` with `name`, `id` |
| `getMessageList` | Candidate messages | `filter` (see below), `maxMessages` | `list/AdapterFrameworkData`, `number`, `warning`, `displayPermissionWarning` |
| `getLoggedMessageBytes` | Payload | `messageKey`, `version`, `archive=false` | base64 payload |

`getMessageList` filter: the XSD sequence is ordered and includes required scalars. In this order: `archive=false`, `dateType=0`, `fromTime`, `nodeId=0`, `onlyFaultyMessages=false`, `retries=0`, `retryInterval=0`, `timesFailed=0`, `toTime`, `wasEdited=false`, `scenarioIDs/String=<ICO ID>`, `returnLogLocations=true`, `onlyLogLocationsWithPayload=true`. Times are ISO 8601 with offset.

Per message use `messageKey`, `referenceID`, `messageID`, `startTime`, and the first non-empty `logLocations/String` (the version).

Result checks (mirror the Python code): fail on `warning` or `displayPermissionWarning`; fail if `number` is missing; fail if `number` or the list size reaches the cap; fail if `number` differs from the list size.

TODO: add request/response samples (anonymized, no credentials).

## 4. Payload handling
- Response is base64; decode (empty payload = error).
- Plain XML: use as is. An XI control envelope without business payload is an error.
- MIME multipart: split parts, ignore XI control parts and non-XML parts, keep business XML parts. Malformed/truncated MIME is an error and nothing is exported. If no business XML part is found, report an error (might be JSON/binary).
- Save payload bytes without reformatting.
- TODO: decide the ABAP approach (`cl_http_utility=>decode_x_base64`, `cl_abap_conv_in_ce`, XSLT/iXML or manual MIME parsing). Use XSLT.

## 5. Output files
- Name: `Msg<ReferenceID or MessageID>_<ScenarioName>_yyyymmdd_hhmmss.xml`. Fallback to the message key only if both IDs are missing.
- Timestamp = SAP `startTime` as returned, no timezone conversion. If missing/invalid: `unknown-start`.
- Sanitize Windows-invalid characters (`<>:"/\|?*` and control chars), trim trailing dots/spaces, limit scenario part to 120 chars, avoid reserved names (CON, PRN, AUX, NUL, COM1-9, LPT1-9).
- Never overwrite; on collision add `_2`, `_3`, ...
- A message can yield several XML parts; each gets its own file with the same rules.
- TODO: where files go (frontend folder via `cl_gui_frontend_services`, or a zip download, or only an ALV). Frontend Folder will be the only option available.

## 6. Technical design (TODO)
- Connection: RFC destination type G (SM59), HTTPS, SSL client in STRUST (import the PO certificate). Credentials: We'll use an SM59 destination called POQ_DOWNLOAD
- HTTP client: `cl_http_client=>create_by_destination`. Timeouts (No handling)
- XML: TODO iXML / `CALL TRANSFORMATION` / proxy generated from WSDL.
- Structure: local classes for (a) PO client, (b) payload parser, (c) file naming/saving, (d) report UI. Unit tests (ABAP Unit) for naming, matching and payload parsing. Prefer the use of design patterns when needed.
- Package / transport: No transport needed for this version, all the objects will be local.

## 7. Security and privacy
- No password persistence; no payload content in logs, messages or traces.
- No Authorization check for the report needed
- Payloads may contain business data even in QA: No restrictions, users are authorized to see sensitive data in case there is.

## 8. UI (TODO)
- Selection screen: ICO, from/to date and time, search text, max messages, output target. ICO field should provide search help to select only one ICO. Search text should be of type string. Output target should also provide search help to select a folder (use cl_gui_frontend_services for that)
- Result: ALV with message key, IDs, start time, saved file name, status/error.
- Visible hint about first-version-only search and the cap.

## 9. Open questions
- [x] PO URL/port and TLS certificate chain (private CA?)
- [x] Credentials handling (SM59 vs. user input) First version will use SM59 destination called POQ\_DOWNLOAD.
- [x] Output target (frontend folder vs. download vs. list only) Frontend folder it is.
- [x] Cancellation approach in dialog vs. background It will be a foreground process since files need to be download to a local PC. User will cancel the session directly if needed.
- [x] Does ECC 7.50 patch level support the classes chosen? Yes.

## 10. Acceptance criteria
- [x] Blank search text returns and saves every message for the ICO/time range.
- [x] Search text saves only matching messages; nonmatching payloads never reach the output.
- [x] Reaching the cap stops with a clear message and saves nothing silently incomplete.
- [x] File names match the scheme and never overwrite.
- [x] One failing message does not stop the others; failures are listed.
