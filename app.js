// BFD Tool v4.1 — Frontend logic
// Local-only email capture (localStorage), Supabase RPC-powered backend

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import {
  APP_VERSION,
  ALLOWED_EMAIL_DOMAIN,
  SUPER_ADMIN,
  SUPABASE_URL,
  SUPABASE_ANON_KEY,
} from "./config.js";

const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
  auth: { persistSession: false },
});

const LS_EMAIL_KEY = "bfd.user.email";
const PAGE_SIZE = 50;

const state = {
  email: null,
  isAdmin: false,
  adminPage: 1,
  adminRows: [],
  adminTotal: 0,
  editRecord: null,
  lastRejected: [], // v4.4: cached from the last bfd_bulk_create for CSV download
};

document.addEventListener("DOMContentLoaded", init);

async function init() {
  bindGate();
  bindApp();
  addManualRow();

  const saved = localStorage.getItem(LS_EMAIL_KEY);
  if (saved && isValidEmail(saved)) {
    await signInWithEmail(saved, true);
  } else {
    showGate();
  }
}

// ============================================================
// Email gate
// ============================================================
function bindGate() {
  $("#gateForm").addEventListener("submit", async (e) => {
    e.preventDefault();
    const email = $("#gateEmail").value.trim().toLowerCase();
    const err = $("#gateError");
    if (!isValidEmail(email)) {
      err.textContent = `Only @${ALLOWED_EMAIL_DOMAIN} emails are allowed.`;
      err.classList.remove("hidden");
      return;
    }
    err.classList.add("hidden");
    await signInWithEmail(email, false);
  });
}

function isValidEmail(email) {
  if (!email || typeof email !== "string") return false;
  const parts = email.toLowerCase().split("@");
  if (parts.length !== 2) return false;
  return parts[1] === ALLOWED_EMAIL_DOMAIN;
}

async function signInWithEmail(email, silent) {
  try {
    const { data, error } = await supabase.rpc("bfd_identify_user", { p_email: email });
    if (error) throw error;
    state.email = email;
    state.isAdmin = !!data?.is_admin;
    localStorage.setItem(LS_EMAIL_KEY, email);
    showApp();
  } catch (err) {
    console.error("signIn failed", err);
    if (!silent) showGateError(err.message || "Failed to sign in.");
    else showGate();
  }
}

function showGateError(msg) {
  const err = $("#gateError");
  err.textContent = msg;
  err.classList.remove("hidden");
}

function showGate() {
  $("#gate").classList.remove("hidden");
  $("#app").classList.add("hidden");
}

function showApp() {
  $("#gate").classList.add("hidden");
  $("#app").classList.remove("hidden");
  $("#userChip").textContent = state.email + (state.isAdmin ? "  ·  admin" : "");
  $$(".admin-only").forEach((el) => el.classList.toggle("hidden", !state.isAdmin));
  switchTab("manual");
}

// ============================================================
// App wiring
// ============================================================
function bindApp() {
  $("#signOutButton").addEventListener("click", () => {
    localStorage.removeItem(LS_EMAIL_KEY);
    state.email = null;
    state.isAdmin = false;
    showGate();
  });

  $$("#tabs .tab").forEach((btn) => {
    btn.addEventListener("click", () => switchTab(btn.dataset.tab));
  });

  $("#addRowButton").addEventListener("click", () => addManualRow());
  $("#submitManualButton").addEventListener("click", submitManualEntries);

  const dropZone = $("#dropZone");
  const csvInput = $("#csvFile");
  dropZone.addEventListener("click", () => csvInput.click());
  dropZone.addEventListener("dragover", (e) => { e.preventDefault(); dropZone.classList.add("dragover"); });
  dropZone.addEventListener("dragleave", () => dropZone.classList.remove("dragover"));
  dropZone.addEventListener("drop", (e) => {
    e.preventDefault(); dropZone.classList.remove("dragover");
    if (e.dataTransfer.files && e.dataTransfer.files[0]) {
      csvInput.files = e.dataTransfer.files;
      onCsvSelected();
    }
  });
  csvInput.addEventListener("change", onCsvSelected);
  $("#uploadCsvButton").addEventListener("click", processCsvUpload);
  $("#downloadTemplateButton").addEventListener("click", downloadTemplate);

  $("#manageSearchButton").addEventListener("click", runManageSearch);
  $("#manageClearButton").addEventListener("click", () => {
    $("#manageSearch").value = "";
    renderManage([]);
  });
  $("#manageSearch").addEventListener("keyup", (e) => { if (e.key === "Enter") runManageSearch(); });

  $("#refreshAdminButton").addEventListener("click", () => loadAdminPage(state.adminPage));
  $("#prevAdminPage").addEventListener("click", () => loadAdminPage(Math.max(1, state.adminPage - 1)));
  $("#nextAdminPage").addEventListener("click", () => loadAdminPage(state.adminPage + 1));
  $("#adminFilter").addEventListener("input", renderAdminTable);
  $("#adminStatusFilter").addEventListener("change", renderAdminTable);

  $("#addAdminButton").addEventListener("click", addAdmin);

  $("#saveRecordButton").addEventListener("click", saveEdit);
  $("#deleteRecordButton").addEventListener("click", deleteEdit);
}

function switchTab(tab) {
  $$("#tabs .tab").forEach((el) => el.classList.toggle("active", el.dataset.tab === tab));
  $$(".panel").forEach((el) => el.classList.toggle("active", el.dataset.panel === tab));
  if (tab === "admin" && state.isAdmin) loadAdminPage(1);
  if (tab === "settings" && state.isAdmin) loadAdminList();
}

// ============================================================
// Banner / toast
// ============================================================
function banner(msg, kind = "info") {
  const el = $("#banner");
  el.className = "banner " + kind;
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(banner._t);
  banner._t = setTimeout(() => el.classList.add("hidden"), 6000);
}

function toast(msg) {
  const el = $("#toast");
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(toast._t);
  toast._t = setTimeout(() => el.classList.add("hidden"), 3000);
}

// ============================================================
// Manual entry
// ============================================================
function addManualRow(prefill = {}) {
  const tbody = $("#manualRows");
  const tr = document.createElement("tr");
  tr.innerHTML = `
    <td><input type="text" data-k="product_id" value="${esc(prefill.product_id || "")}" required /></td>
    <td><input type="text" data-k="sku" value="${esc(prefill.sku || "")}" required /></td>
    <td>
      <select data-k="location" required>
        <option value="All Location"${(prefill.location || "All Location") === "All Location" ? " selected" : ""}>All Location</option>
        <option value="Hyderabad"${prefill.location === "Hyderabad" ? " selected" : ""}>Hyderabad</option>
        <option value="Bangalore"${prefill.location === "Bangalore" ? " selected" : ""}>Bangalore</option>
      </select>
    </td>
    <td>
      <select data-k="discount_type">
        <option value="Percentage">Percentage</option>
        <option value="Flat Amount">Flat Amount</option>
      </select>
    </td>
    <td><input type="text" data-k="discount_value" placeholder="25% or 499" /></td>
    <td><input type="date" data-k="start_date" /></td>
    <td><input type="date" data-k="end_date" /></td>
    <td>
      <select data-k="bfd_type">
        <option value="Normal">Normal</option>
        <option value="Event">Event</option>
      </select>
    </td>
    <td><button class="icon-btn" type="button" data-action="remove">×</button></td>
  `;
  tr.querySelector('[data-action="remove"]').addEventListener("click", () => tr.remove());
  tbody.appendChild(tr);
}

function readManualRows() {
  const rows = [];
  $$("#manualRows tr").forEach((tr) => {
    const row = {};
    tr.querySelectorAll("[data-k]").forEach((el) => {
      row[el.dataset.k] = el.value.trim();
    });
    if (row.product_id || row.discount_value || row.start_date) rows.push(row);
  });
  return rows;
}

async function submitManualEntries() {
  const rows = readManualRows();
  if (rows.length === 0) return banner("Add at least one row.", "error");
  // v4.3: SKU mandatory — reject the whole submit if any row is missing it.
  const missingSkuAt = rows.findIndex((r) => !r.sku || !r.sku.trim());
  if (missingSkuAt >= 0) {
    return banner(`SKU is required (row ${missingSkuAt + 1} is missing a SKU).`, "error");
  }
  // v4.4: Location mandatory and must be one of the three allowed values.
  const badLocAt = rows.findIndex(
    (r) => !["All Location", "Hyderabad", "Bangalore"].includes((r.location || "").trim())
  );
  if (badLocAt >= 0) {
    return banner(
      `Location is required on row ${badLocAt + 1} (must be All Location, Hyderabad, or Bangalore).`,
      "error"
    );
  }
  const { data, error } = await supabase.rpc("bfd_bulk_create", {
    p_email: state.email,
    p_rows: rows,
  });
  if (error) return banner(error.message, "error");
  const summary = data || {};
  handleBulkSummary(summary, "manual-entries");
  if ((summary.created || 0) > 0) {
    $("#manualRows").innerHTML = "";
    addManualRow();
  }
}

// ============================================================
// CSV Upload
// ============================================================
function onCsvSelected() {
  const f = $("#csvFile").files[0];
  if (!f) return;
  $("#csvFileName").textContent = f.name;
  $("#uploadCsvButton").disabled = false;
}

async function processCsvUpload() {
  const f = $("#csvFile").files[0];
  if (!f) return;
  const text = await f.text();
  const rows = parseCsv(text);
  if (!rows.length) return banner("CSV had no valid rows.", "error");
  const { data, error } = await supabase.rpc("bfd_bulk_create", {
    p_email: state.email,
    p_rows: rows,
  });
  if (error) return banner(error.message, "error");
  handleBulkSummary(data || {}, "csv-upload");
  $("#csvFile").value = "";
  $("#csvFileName").textContent = "No file selected";
  $("#uploadCsvButton").disabled = true;
}

function parseCsv(text) {
  const lines = text.split(/\r?\n/).filter((l) => l.trim() && !l.trim().startsWith("#"));
  if (lines.length === 0) return [];
  const header = splitCsvLine(lines[0]).map(normalizeHeader);
  const idx = {
    product_id: findIdx(header, ["product_id", "product id", "product", "pid"]),
    sku: findIdx(header, ["sku"]),
    location: findIdx(header, ["location", "loc", "city"]),
    discount_type: findIdx(header, ["discount_type", "discount type", "type"]),
    discount_value: findIdx(header, ["discount_value", "discount value", "value"]),
    start_date: findIdx(header, ["start_date", "start date", "start"]),
    end_date: findIdx(header, ["end_date", "end date", "end"]),
    bfd_type: findIdx(header, ["bfd_type", "bfd type"]),
  };
  const rows = [];
  for (let i = 1; i < lines.length; i++) {
    const parts = splitCsvLine(lines[i]);
    const row = {
      product_id: parts[idx.product_id] || "",
      sku: idx.sku >= 0 ? parts[idx.sku] || "" : "",
      location: idx.location >= 0 ? parts[idx.location] || "" : "",
      discount_type: parts[idx.discount_type] || "",
      discount_value: parts[idx.discount_value] || "",
      start_date: parts[idx.start_date] || "",
      end_date: parts[idx.end_date] || "",
      bfd_type: idx.bfd_type >= 0 ? parts[idx.bfd_type] || "Normal" : "Normal",
    };
    // v4.3/v4.4: product_id, sku, and location are all required.
    // Rows missing any of them are still pushed so the server can
    // reject them with a reason (keeps the rejected-rows CSV useful).
    if (row.product_id || row.sku || row.location || row.discount_value) {
      rows.push(row);
    }
  }
  return rows;
}

function splitCsvLine(line) {
  const out = [];
  let cur = "";
  let inQ = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (inQ) {
      if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++; }
      else if (ch === '"') inQ = false;
      else cur += ch;
    } else {
      if (ch === ",") { out.push(cur); cur = ""; }
      else if (ch === '"') inQ = true;
      else cur += ch;
    }
  }
  out.push(cur);
  return out.map((s) => s.trim());
}

function normalizeHeader(h) { return (h || "").trim().toLowerCase(); }
function findIdx(arr, candidates) {
  for (const c of candidates) { const i = arr.indexOf(c); if (i >= 0) return i; }
  return -1;
}

// ============================================================
// Bulk-create summary + rejected-rows CSV download (v4.4)
// ============================================================
/**
 * Surface a summary banner after bfd_bulk_create. If any rows were
 * rejected, also expose a one-click "Download rejected rows CSV"
 * that includes the original row fields + reason + conflict_bfd_id
 * (filled in when the rejection was an overlap with an existing BFD).
 */
function handleBulkSummary(summary, sourceLabel) {
  const created = summary.created || 0;
  const split = summary.split || 0;
  const rejected = summary.rejected || 0;
  const rejectedRows = Array.isArray(summary.rejected_rows) ? summary.rejected_rows : [];

  const preview = (summary.errors || []).slice(0, 3).join("; ");
  banner(
    `${sourceLabel === "csv-upload" ? "CSV" : "Submitted"}: ${created} created · ${split} split · ${rejected} rejected${preview ? " — " + preview : ""}`,
    rejected ? "error" : "success"
  );

  if (rejected > 0 && rejectedRows.length) {
    state.lastRejected = rejectedRows;
    ensureRejectedDownloadButton(sourceLabel);
  } else {
    removeRejectedDownloadButton();
  }
}

function ensureRejectedDownloadButton(/* sourceLabel */) {
  // Render a "Download rejected rows (CSV)" button in a dedicated slot
  // right below the banner. Using a sibling (not a banner child) keeps
  // the button alive even when banner() later rewrites its textContent.
  const banner = $("#banner");
  if (!banner || !banner.parentNode) return;
  let slot = document.getElementById("rejectedSlot");
  if (!slot) {
    slot = document.createElement("div");
    slot.id = "rejectedSlot";
    slot.style.margin = "8px 24px 0";
    banner.parentNode.insertBefore(slot, banner.nextSibling);
  }
  slot.innerHTML = "";
  const count = (state.lastRejected || []).length;
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "btn btn-secondary";
  btn.textContent = `Download rejected rows (${count}) as CSV`;
  btn.addEventListener("click", downloadRejectedCsv);
  slot.appendChild(btn);
}

function removeRejectedDownloadButton() {
  const slot = document.getElementById("rejectedSlot");
  if (slot) slot.remove();
}

function downloadRejectedCsv() {
  const rows = state.lastRejected || [];
  if (!rows.length) return banner("No rejected rows to download.", "error");
  const headers = [
    "row_index",
    "product_id",
    "sku",
    "location",
    "discount_type",
    "discount_value",
    "start_date",
    "end_date",
    "bfd_type",
    "conflict_bfd_id",
    "reason",
  ];
  const csvLines = [headers.join(",")];
  for (const r of rows) {
    const src = r.row || {};
    csvLines.push(
      [
        r.index ?? "",
        src.product_id ?? "",
        src.sku ?? "",
        src.location ?? "",
        src.discount_type ?? "",
        src.discount_value ?? "",
        src.start_date ?? "",
        src.end_date ?? "",
        src.bfd_type ?? "",
        r.conflict_bfd_id ?? "",
        r.reason ?? "",
      ]
        .map(csvCell)
        .join(",")
    );
  }
  const blob = new Blob([csvLines.join("\n")], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  const stamp = new Date().toISOString().slice(0, 19).replace(/[:T]/g, "-");
  a.href = url;
  a.download = `bfd_rejected_${stamp}.csv`;
  a.click();
  URL.revokeObjectURL(url);
}

function csvCell(v) {
  const s = v == null ? "" : String(v);
  // Quote if it contains comma, quote, or newline.
  if (/[",\n\r]/.test(s)) return `"${s.replace(/"/g, '""')}"`;
  return s;
}

function downloadTemplate() {
  const csv = [
    "# BFD Tool CSV template. Lines starting with # are ignored.",
    "# product_id, sku, location are all required.",
    "# location must be one of: All Location, Hyderabad, Bangalore.",
    "product_id,sku,location,discount_type,discount_value,start_date,end_date,bfd_type",
    "P-1001,SKU-A,All Location,Percentage,25%,2026-05-01,2026-05-15,Normal",
    "P-1002,SKU-B,Hyderabad,Flat Amount,499,2026-05-10,2026-05-20,Event",
    "P-1003,SKU-C,Bangalore,Percentage,15%,2026-06-01,2026-06-07,Normal",
  ].join("\n");
  const blob = new Blob([csv], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url; a.download = "bfd_template.csv"; a.click();
  URL.revokeObjectURL(url);
}

// ============================================================
// Manage (search / edit / delete)
// ============================================================
async function runManageSearch() {
  const q = $("#manageSearch").value.trim();
  if (!q) return;
  const { data, error } = await supabase.rpc("bfd_search", { p_email: state.email, p_query: q });
  if (error) return banner(error.message, "error");
  renderManage(data || []);
}

function renderManage(rows) {
  const tbody = $("#manageTableBody");
  if (!rows.length) {
    tbody.innerHTML = `<tr><td colspan="10" class="empty-cell">No records found.</td></tr>`;
    return;
  }
  tbody.innerHTML = rows.map((r) => rowHtml(r, false)).join("");
  bindRowActions(tbody, rows);
}

function rowHtml(r, showUploader) {
  const status = r.status || "Expired";
  const type = r.bfd_type || "Normal";
  const canEdit = status !== "Expired" || state.isAdmin;
  return `<tr>
    <td><strong>${esc(r.bfd_id)}</strong></td>
    <td>${esc(r.product_id)}</td>
    <td>${esc(r.sku || "")}</td>
    <td>${esc(r.location || "")}</td>
    <td>${esc(formatDiscount(r))}</td>
    <td>${esc(fmtDate(r.start_date))}</td>
    <td>${esc(fmtDate(r.end_date))}</td>
    <td><span class="badge badge-${type.toLowerCase()}">${esc(type)}</span></td>
    <td><span class="badge badge-${status.toLowerCase()}">${esc(status)}</span></td>
    ${showUploader ? `<td>${esc(r.uploaded_by || "")}</td>` : ""}
    <td class="row-actions">
      <button class="icon-btn" data-a="edit" data-id="${esc(r.bfd_id)}" ${canEdit ? "" : "disabled"}>Edit</button>
      <button class="icon-btn" data-a="delete" data-id="${esc(r.bfd_id)}" ${canEdit ? "" : "disabled"}>Del</button>
    </td>
  </tr>`;
}

function bindRowActions(tbody, rows) {
  tbody.querySelectorAll("[data-a]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const id = btn.dataset.id;
      const rec = rows.find((r) => r.bfd_id === id);
      if (!rec) return;
      if (btn.dataset.a === "edit") openEdit(rec, false);
      else openEdit(rec, true);
    });
  });
}

function formatDiscount(r) {
  if (r.discount_type === "Percentage") return `${r.discount_value}`.includes("%") ? r.discount_value : r.discount_value + "%";
  return "₹" + (r.discount_value || "");
}

function fmtDate(d) {
  if (!d) return "";
  const dt = typeof d === "string" ? d.slice(0, 10) : new Date(d).toISOString().slice(0, 10);
  const parts = dt.split("-");
  if (parts.length !== 3) return dt;
  return `${parts[2]}-${parts[1]}-${parts[0]}`;
}

// ============================================================
// Edit / Delete modal
// ============================================================
function openEdit(rec, focusDelete) {
  state.editRecord = rec;
  $("#editTitle").textContent = rec.bfd_id;
  $("#editProductId").value = rec.product_id || "";
  $("#editSku").value = rec.sku || "";
  $("#editLocation").value = ["All Location", "Hyderabad", "Bangalore"].includes(rec.location)
    ? rec.location
    : "All Location";
  $("#editDiscountType").value = rec.discount_type || "Percentage";
  $("#editDiscountValue").value = stripPct(rec.discount_value);
  $("#editStartDate").value = toInputDate(rec.start_date);
  $("#editEndDate").value = toInputDate(rec.end_date);
  $("#editBfdType").value = rec.bfd_type || "Normal";
  $("#deleteReason").value = "";

  const status = rec.status || "Expired";
  const canEditAll = status === "Upcoming" || state.isAdmin;
  const canEditEnd = status === "Active" || state.isAdmin;

  ["editProductId", "editSku", "editLocation", "editDiscountType", "editDiscountValue", "editStartDate", "editBfdType"].forEach((id) => {
    $("#" + id).disabled = !canEditAll;
  });
  $("#editEndDate").disabled = !(canEditAll || canEditEnd);

  $("#editHelp").textContent = canEditAll
    ? "Upcoming BFD — all fields editable."
    : canEditEnd
    ? "Active BFD — only End Date can be changed."
    : "Expired BFD — read only.";

  $("#saveRecordButton").disabled = status === "Expired" && !state.isAdmin;
  $("#deleteRecordButton").disabled = status === "Expired" && !state.isAdmin;

  $("#editDialog").showModal();
  if (focusDelete) setTimeout(() => $("#deleteReason").focus(), 50);
}

async function saveEdit() {
  const r = state.editRecord;
  const sku = $("#editSku").value.trim();
  const location = $("#editLocation").value;
  // v4.3: SKU is mandatory on every edit path.
  if (!sku) return banner("SKU is required.", "error");
  // v4.4: Location mandatory and must be one of the three allowed values.
  if (!["All Location", "Hyderabad", "Bangalore"].includes(location)) {
    return banner("Location is required (All Location, Hyderabad, or Bangalore).", "error");
  }
  const payload = {
    p_email: state.email,
    p_bfd_id: r.bfd_id,
    p_product_id: $("#editProductId").value.trim(),
    p_sku: sku,
    p_discount_type: $("#editDiscountType").value,
    p_discount_value: $("#editDiscountValue").value.trim(),
    p_start_date: $("#editStartDate").value,
    p_end_date: $("#editEndDate").value,
    p_bfd_type: $("#editBfdType").value,
    p_location: location,
  };
  const { error } = await supabase.rpc("bfd_edit", payload);
  if (error) return banner(error.message, "error");
  $("#editDialog").close();
  banner(`Saved ${r.bfd_id}.`, "success");
  runManageSearch();
  if (state.isAdmin) loadAdminPage(state.adminPage);
}

async function deleteEdit() {
  const r = state.editRecord;
  const reason = $("#deleteReason").value.trim();
  if (!reason) return banner("Please enter a delete reason.", "error");
  const { error } = await supabase.rpc("bfd_delete", {
    p_email: state.email,
    p_bfd_id: r.bfd_id,
    p_reason: reason,
  });
  if (error) return banner(error.message, "error");
  $("#editDialog").close();
  banner(`Deleted ${r.bfd_id}.`, "success");
  runManageSearch();
  if (state.isAdmin) loadAdminPage(state.adminPage);
}

// ============================================================
// Admin panel
// ============================================================
async function loadAdminPage(page) {
  state.adminPage = page;
  const { data, error } = await supabase.rpc("bfd_admin_list", {
    p_email: state.email,
    p_page: page,
    p_page_size: PAGE_SIZE,
  });
  if (error) return banner(error.message, "error");
  state.adminRows = data?.rows || [];
  state.adminTotal = data?.total || 0;
  $("#adminPagerLabel").textContent = `Page ${page} of ${Math.max(1, Math.ceil(state.adminTotal / PAGE_SIZE))} · ${state.adminTotal} records`;
  renderAdminTable();
}

function renderAdminTable() {
  const q = $("#adminFilter").value.trim().toLowerCase();
  const stFilter = $("#adminStatusFilter").value;
  const tbody = $("#adminTableBody");
  const filtered = state.adminRows.filter((r) => {
    if (stFilter && r.status !== stFilter) return false;
    if (!q) return true;
    const blob = `${r.bfd_id} ${r.product_id} ${r.sku} ${r.uploaded_by}`.toLowerCase();
    return blob.includes(q);
  });
  if (!filtered.length) {
    tbody.innerHTML = `<tr><td colspan="10" class="empty-cell">No records on this page match.</td></tr>`;
    return;
  }
  tbody.innerHTML = filtered.map((r) => rowHtml(r, true)).join("");
  bindRowActions(tbody, filtered);
}

// ============================================================
// Admin settings
// ============================================================
async function loadAdminList() {
  const { data, error } = await supabase.rpc("bfd_admin_users_list", { p_email: state.email });
  if (error) return banner(error.message, "error");
  const tbody = $("#adminListBody");
  if (!data?.length) {
    tbody.innerHTML = `<tr><td colspan="4" class="empty-cell">No admins configured.</td></tr>`;
    return;
  }
  tbody.innerHTML = data.map((a) => {
    const isSuper = a.email === SUPER_ADMIN;
    return `<tr>
      <td>${esc(a.email)}${isSuper ? ' <span class="badge badge-normal">super</span>' : ""}</td>
      <td>${esc(a.added_by || "")}</td>
      <td>${esc(fmtDate(a.added_on))}</td>
      <td class="row-actions">
        <button class="icon-btn" data-a="rm" data-email="${esc(a.email)}" ${isSuper ? "disabled" : ""}>Remove</button>
      </td>
    </tr>`;
  }).join("");
  tbody.querySelectorAll("[data-a='rm']").forEach((btn) => {
    btn.addEventListener("click", () => removeAdmin(btn.dataset.email));
  });
}

async function addAdmin() {
  const email = $("#newAdminEmail").value.trim().toLowerCase();
  if (!isValidEmail(email)) return banner("Only @" + ALLOWED_EMAIL_DOMAIN + " emails.", "error");
  const { error } = await supabase.rpc("bfd_admin_add", { p_email: state.email, p_new_admin: email });
  if (error) return banner(error.message, "error");
  $("#newAdminEmail").value = "";
  banner(`Added admin ${email}.`, "success");
  loadAdminList();
}

async function removeAdmin(email) {
  if (!confirm(`Remove admin ${email}?`)) return;
  const { error } = await supabase.rpc("bfd_admin_remove", { p_email: state.email, p_target: email });
  if (error) return banner(error.message, "error");
  banner(`Removed admin ${email}.`, "success");
  loadAdminList();
}

// ============================================================
// Utils
// ============================================================
function $(s) { return document.querySelector(s); }
function $$(s) { return Array.from(document.querySelectorAll(s)); }
function esc(s) { return String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[c])); }
function stripPct(v) { return String(v || "").replace(/%\s*$/, ""); }
function toInputDate(d) {
  if (!d) return "";
  if (typeof d === "string") return d.slice(0, 10);
  try { return new Date(d).toISOString().slice(0, 10); } catch { return ""; }
}
