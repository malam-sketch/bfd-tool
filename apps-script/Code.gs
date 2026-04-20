/**
 * BFD Tool v4.5 — Google Apps Script sync
 * --------------------------------------------------------
 * Bound to the "BFD Tool v4.1 - Master" Google Sheet.
 * Script ID: 10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI
 *
 * Pulls bfd_export_all() from Supabase on a 5-minute trigger
 * and mirrors three tabs: Discounts, BFD Deleted, Admins.
 *
 * Entry points:
 *   - setup()            : create/refresh the three tabs.
 *   - syncFromSupabase() : pull + rewrite tabs (used by trigger).
 *   - installTrigger()   : install the 5-minute time-based trigger.
 *   - onOpen()           : attach "BFD Sync" menu to the sheet.
 *
 * SECURITY: the admin email + anon key are embedded. Do not share
 * this Apps Script file outside FirstClub.
 */

// ============ CONFIG ============
var SUPABASE_URL  = 'https://zoloimrouvalyobzoeia.supabase.co';
var SUPABASE_ANON = 'sb_publishable__t09BgyMJWz8CqDBnelllg_T8yPVzPf';
var ADMIN_EMAIL   = 'malam@firstclub.co.in';

var TAB_DISCOUNTS = 'Discounts';
var TAB_DELETED   = 'BFD Deleted';
var TAB_ADMINS    = 'Admins';

var HEADERS_DISCOUNTS = [
  'BFD ID','Timestamp','Uploaded By','Product ID','SKU',
  'Discount Type','Discount Value','Start Date','End Date',
  'BFD Type','Parent BFD ID','Status','Modified By','Modified On','Location'
];
var HEADERS_DELETED = [
  'BFD ID','Timestamp','Uploaded By','Product ID','SKU',
  'Discount Type','Discount Value','Start Date','End Date',
  'BFD Type','Parent BFD ID','Original Status',
  'Deleted By','Deleted On','Delete Reason','Location'
];
var HEADERS_ADMINS = ['Email','Added By','Added On'];

// ============ SETUP ============
function setup() {
  var ss = SpreadsheetApp.getActive();
  ensureTab_(ss, TAB_DISCOUNTS, HEADERS_DISCOUNTS);
  ensureTab_(ss, TAB_DELETED,   HEADERS_DELETED);
  ensureTab_(ss, TAB_ADMINS,    HEADERS_ADMINS);
  SpreadsheetApp.getUi().alert('Tabs created. Run installTrigger() to start 5-minute sync.');
}

function ensureTab_(ss, name, headers) {
  var sh = ss.getSheetByName(name);
  if (!sh) sh = ss.insertSheet(name);
  sh.clear();
  sh.getRange(1, 1, 1, headers.length).setValues([headers])
    .setBackground('#0b1b30').setFontColor('#ffffff').setFontWeight('bold');
  sh.setFrozenRows(1);
  return sh;
}

// ============ SYNC ============
function syncFromSupabase() {
  var payload = rpc_('bfd_export_all', {});
  var ss = SpreadsheetApp.getActive();
  writeSheet_(ss, TAB_DISCOUNTS, HEADERS_DISCOUNTS, (payload.discounts || []).map(mapDiscount_));
  writeSheet_(ss, TAB_DELETED,   HEADERS_DELETED,   (payload.deleted   || []).map(mapDeleted_));
  writeSheet_(ss, TAB_ADMINS,    HEADERS_ADMINS,    (payload.admins    || []).map(mapAdmin_));
}

function mapDiscount_(r) {
  return [
    r.bfd_id, fmtTs_(r.timestamp), r.uploaded_by, r.product_id, r.sku || '',
    r.discount_type, r.discount_value, fmtDate_(r.start_date), fmtDate_(r.end_date),
    r.bfd_type, r.parent_bfd_id || '', r.status,
    r.modified_by || '', fmtTs_(r.modified_on),
    r.location || 'All Location'
  ];
}
function mapDeleted_(r) {
  return [
    r.bfd_id, fmtTs_(r.timestamp), r.uploaded_by, r.product_id, r.sku || '',
    r.discount_type, r.discount_value, fmtDate_(r.start_date), fmtDate_(r.end_date),
    r.bfd_type, r.parent_bfd_id || '', r.original_status,
    r.deleted_by, fmtTs_(r.deleted_on), r.delete_reason,
    r.location || 'All Location'
  ];
}
function mapAdmin_(r) { return [r.email, r.added_by || '', fmtTs_(r.added_on)]; }

function writeSheet_(ss, name, headers, rows) {
  var sh = ss.getSheetByName(name);
  if (!sh) sh = ensureTab_(ss, name, headers);
  sh.clearContents();
  sh.getRange(1, 1, 1, headers.length).setValues([headers])
    .setBackground('#0b1b30').setFontColor('#ffffff').setFontWeight('bold');
  if (rows.length) {
    sh.getRange(2, 1, rows.length, headers.length).setValues(rows);
  }
}

// ============ TRIGGER ============
function installTrigger() {
  var triggers = ScriptApp.getProjectTriggers();
  triggers.forEach(function (t) {
    if (t.getHandlerFunction() === 'syncFromSupabase') ScriptApp.deleteTrigger(t);
  });
  ScriptApp.newTrigger('syncFromSupabase').timeBased().everyMinutes(5).create();
  SpreadsheetApp.getUi().alert('5-minute sync trigger installed.');
}

// ============ HELPERS ============
function rpc_(fn, body) {
  var res = UrlFetchApp.fetch(SUPABASE_URL + '/rest/v1/rpc/' + fn, {
    method: 'post',
    contentType: 'application/json',
    headers: {
      'apikey': SUPABASE_ANON,
      'Authorization': 'Bearer ' + SUPABASE_ANON,
      'Content-Profile': 'public'
    },
    payload: JSON.stringify(body || {}),
    muteHttpExceptions: true
  });
  var code = res.getResponseCode();
  var text = res.getContentText();
  if (code >= 300) throw new Error('Supabase RPC ' + fn + ' ' + code + ': ' + text);
  try { return JSON.parse(text); } catch (e) { return text; }
}

function fmtDate_(v) {
  if (!v) return '';
  var s = String(v).substring(0, 10);
  var m = s.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  return m ? (m[3] + '-' + m[2] + '-' + m[1]) : s;
}
function fmtTs_(v) {
  if (!v) return '';
  try { return Utilities.formatDate(new Date(v), Session.getScriptTimeZone(), 'yyyy-MM-dd HH:mm'); } catch (e) { return String(v); }
}

// ============ MENU ============
function onOpen() {
  SpreadsheetApp.getUi()
    .createMenu('BFD Sync')
    .addItem('Set up tabs', 'setup')
    .addItem('Sync now', 'syncFromSupabase')
    .addItem('Install 5-min trigger', 'installTrigger')
    .addToUi();
}
