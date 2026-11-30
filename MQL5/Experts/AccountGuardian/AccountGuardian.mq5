//+------------------------------------------------------------------+
//| AccountGuardian.mq5                                              |
//| Account-level lockout EA. Event wiring only (SPEC v0.1 sec 1).   |
//| The trade API is reached from Sweep.mqh alone (SPEC 1, ENF-S2). |
//+------------------------------------------------------------------+
#property copyright "AccountGuardian"
#property version   "1.00"
#property strict
#property description "Account-level lockout guardian. On a daily loss breach it locks the state machine until the next day anchor and, while locked, flattens every position and deletes every pending order on the account through Sweep.mqh, the only file that reaches the trade API."

#include <AccountGuardian/Log.mqh>
#include <AccountGuardian/Clock.mqh>
#include <AccountGuardian/State.mqh>
#include <AccountGuardian/Persist.mqh>
#include <AccountGuardian/Pnl.mqh>
#include <AccountGuardian/Sweep.mqh>
#include <AccountGuardian/AlertQueue.mqh>
#include <AccountGuardian/ManualLockout.mqh>
#include <AccountGuardian/LockoutPanel.mqh>

//--- core config class: malformed means the EA refuses to run (Q4). R10,
//--- D1f (FINAL 2026-09-03): both limits are mandatory list inputs, the
//--- backing integer is the value, any non member refuses init, and there
//--- is no disable path. Defaults FINAL 2026-09-03: the top of each list.
input ENUM_AG_DAILY_LOSS_PERCENT  DailyLossPercent  = AG_DLP_5_50; // Daily loss limit, percent of day-anchor base
input ENUM_AG_DAILY_LOSS_CURRENCY DailyLossCurrency = AG_DLC_200;  // Daily loss limit, account currency
//--- optional config class: malformed means feature off plus WARN
input bool                   WeeklyReportEnabled    = true;  // Weekly measurement and reporting
input ENUM_AG_LOG_VERBOSITY  LogVerbosity           = AG_LOG_NORMAL; // Journal verbosity

bool g_weekly_enabled      = true;
bool g_owns_mutex          = false;
bool g_resumed_from_halt   = false;
bool g_timer_armed         = false;
int  g_timer_ticks         = 0;
bool g_init_refused        = false;

#define AG_LIFE_INTERVAL_SECONDS 30

//--- R10, D7b and D11a (FINAL 2026-09-03): four former inputs are now
//--- compile-time constants, the AG_LIFE_INTERVAL_SECONDS precedent of
//--- 2026-07-29: "a config value that can disable the fail-visible
//--- guarantee belongs to the core class or nowhere. Nowhere is simpler."
//--- Values are the ruled defaults, unchanged. Formerly the inputs
//--- SweepPeriodSeconds, HistoryStablePolls, CrashLoopMaxInits and
//--- CrashLoopWindowSeconds; this comment is the only place the four old
//--- names survive in the tree, which static row R10-S2 checks.
#define AG_SWEEP_PERIOD_SECONDS       1
#define AG_HISTORY_STABLE_POLLS       3
#define AG_CRASH_LOOP_MAX_INITS       3
#define AG_CRASH_LOOP_WINDOW_SECONDS  300

//--- Phase 1 PnL evaluation state (A6, 4.3a/4.3b/4.4). All in-memory,
//--- none persisted (never-loaded-never-written): a restart re-derives
//--- everything from TimeCurrent and broker history.
long     g_ag_last_deal_count      = -1;    // Q9 coherence baseline
bool     g_ag_breach_deferred_once = false; // Q9 one-shot deferral flag
bool     g_ag_degraded             = false; // Q10 DEGRADED marker
datetime g_ag_last_logged_anchor   = 0;     // monotonic rollover-line latch (2.1)
bool     g_ag_rollover_seeded      = false; // latch seeded on the first ACTIVE pass, logging nothing
datetime g_ag_last_breach_alert    = 0;     // Q2 ALERT cadence, local clock
datetime g_ag_last_anchor_alert    = 0;     // Q8-amendment ALERT cadence, local clock
datetime g_ag_last_locklevel_log   = 0;     // version 1 lock level line cadence, local clock
bool     g_ag_have_pnl_numbers     = false; // false until the first ACTIVE pass completes
bool     g_ag_resyncing            = false; // Q10 NEW RULING 2026-08-09: gates reconnect on AgHistoryStable
datetime g_ag_last_anchor          = 0;
double   g_ag_last_realized        = 0.0;
double   g_ag_last_floating        = 0.0;
double   g_ag_last_base            = 0.0;
double   g_ag_last_limit           = 0.0;
double   g_ag_last_pnl             = 0.0;

//--- Phase 2 Stage 3 (lock semantics). All in-memory, none persisted.
//--- QUOTE FRESHNESS, ruling THREE 2026-08-18. Measured as a purely local
//--- delta and never by clock arithmetic, so it cannot inherit the broker
//--- DST peg the decision log still has open until the October harvest. This is
//--- the A1/A3 clock class, a liveness measure and not an anchor decision,
//--- so TimeLocal is the correct source here exactly as it is for the
//--- proof-of-life interval.
//---
//--- IT NEVER GATES A DECISION. The stale quote ruling of 2026-08-18 is
//--- explicit that the mechanism may log but may never suppress, delay or
//--- gate a breach decision, and ruling THREE reads it only to SIZE the
//--- consequence after the decision has already been taken. The breach
//--- itself is declared from the frozen quote exactly as ruled.
datetime g_ag_last_server_seen     = 0;
datetime g_ag_last_tick_local      = 0;

//--- RATIFIED 2026-08-18, FINAL in DECISIONS of that date. Ruling THREE
//--- named the frozen-clock CONDITION as the trigger without naming a
//--- threshold, and this value closed that gap on its own ruling rather
//--- than by inheritance from the four-part proposal, whose threshold the
//--- stale quote ruling had declared MOOT in its role as a GATE. Grounds
//--- on the record: 120 s cannot false-fire on XAUUSD in an open session
//--- where ticks arrive many times a second, and it catches the measured
//--- 62-minute break within two LIFE lines. Compile-time constant and
//--- deliberately not an input, the AG_LIFE_INTERVAL and AG_MUTEX_STALE
//--- precedent: a value able to disable a guarantee is core or nowhere.
#define AG_QUOTE_FROZEN_SECONDS 120

//--- Q6 input-change-while-locked witness. The two limit inputs as they read
//--- at the moment of breach, held in memory only. NOT persisted: the state
//--- file is charter-constrained to lock state (Amendment 2a FINAL) and the
//--- snapshot it does carry is limit and base, which is what Q6 requires for
//--- judging the window. These two exist solely so a change can be NAMED in
//--- the WARN; enforcement never reads them.
double   g_ag_locked_in_percent    = 0.0;
double   g_ag_locked_in_currency   = 0.0;
datetime g_ag_last_inputchg_warn   = 0;   // cadence, local clock
//--- False until a lock is declared in THIS session's image. Without it, a
//--- Stage 4 boot that restores a lock from the file witness would compare
//--- live inputs against a default-constructed 0.0 and emit a change WARN
//--- that names a change nobody made. Stage 4 seeds the two values above
//--- from the live inputs at restore and sets this true.
bool     g_ag_lock_inputs_captured = false;

//--- Phase 2 Stage 6 (observability). EVERY GLOBAL BELOW IS WRITE-BY-THE-
//--- TIMER, READ-BY-THE-LOGGER, AND READ BY NOTHING ELSE. That is not a
//--- convention, it is the stage's own static acceptance row: question SIX
//--- ships these as logging that may never suppress, delay or gate a
//--- decision, and a grep proving no decision path reads them is what makes
//--- that checkable rather than asserted. They are deliberately kept
//--- separate from g_ag_degraded, which the Q10 gate sets and the numbers
//--- field reads, precisely so the two cannot be confused.
//--- Readers of g_ag_obs_connected, both loggers: AgObservabilityNote for
//--- the waiting_on note, and since the D2D4 build AgPnlNumbersString for
//--- the DEGRADED| prefix on the LOCKED numbers group (ruling
//--- D2D4-6(a) of 2026-09-09). Neither is a decision path.
bool     g_ag_obs_connected        = true;    // TERMINAL_CONNECTED, sampled every tick
bool     g_ag_obs_resync_prev      = false;   // edge detector for the RESYNC lines

//--- TELEGRAM ALERTS, TG-1 (B) of 2026-10-20, design addendum
//--- docs/PLAN_TELEGRAM_ALERTS_ADDENDUM_TG1B.md. THE EA MAKES NO NETWORK
//--- CALL: it writes one file, the alert queue, and the alerts service reads
//--- it and sends. EVERY GLOBAL BELOW IS WRITTEN BY THE PERMISSION READ, THE
//--- ALERT PRODUCER OR THE QUEUE CODE AND READ BY THE BANNER, THE LIFE LINE
//--- BUILDER, THEIR OWN JOURNAL LINES AND ALERTS, AND THE PRODUCER ONLY. No
//--- state, transition, breach test, sweep branch or expiry reads any of
//--- them, which static row TG-S16 checks by grep, the Stage 6 discipline.
#define AG_BUILD_LABEL "PTL1"
//--- the account wide trade permission, read once per tick in every state
//--- (S12 in ACTIVE, rulings of 2026-10-20 and 2026-10-21)
bool     g_ag_tp_blocked          = false;
string   g_ag_tp_block_name       = "";     // the Q3 name, as AgTradeBlockName gives it
int      g_ag_tp_block_code       = 0;      // 1 to 4 in the AgTradeBlockName order
bool     g_ag_tp_episode          = false;  // a local journal episode is open, outside LOCKED
int      g_ag_tp_episode_state    = 0;      // the guardian state the episode belongs to
string   g_ag_tp_episode_name     = "";
int      g_ag_tp_episode_ticks    = 0;      // for the AG_SWEEP_CADENCE_PASSES journal cadence
//--- the queue model, in memory, written through AgAtomicWrite (quiet)
AgTgEvent g_ag_tgq_events[];
int      g_ag_tgq_count           = 0;
long     g_ag_tgq_next_seq        = 1;
long     g_ag_tgq_latch_anchor    = 0;      // the S9 latch's day anchor
int      g_ag_tgq_s9_mask         = 0;      // the S9 levels fired
bool     g_ag_tgq_loaded          = false;  // never loaded never written, applied by choice
bool     g_ag_tgq_dirty           = false;
datetime g_ag_tgq_last_write      = 0;      // local clock, A1 class
int      g_ag_tgq_deferred        = 0;      // failed writes since the last success
datetime g_ag_tgq_last_deferred   = 0;      // cadence of the deferral line
datetime g_ag_tgq_last_load_warn  = 0;      // cadence of the load retry WARN
AgTgEvent g_ag_tgq_held[];                  // pushed before the load succeeded
int      g_ag_tgq_held_count      = 0;
//--- the producer's memory of the last tick, reset in OnInit
int      g_ag_tgp_prev_state      = 0;
datetime g_ag_tgp_prev_locked_until = 0;
bool     g_ag_tgp_first_exit_done = false;  // the first SYNCING exit after this init
bool     g_ag_tgp_s1_pending      = false;  // S1 waits for the first completed ACTIVE pass
bool     g_ag_tgp_s8_pending      = false;  // an expiry seen, its outcome not yet
datetime g_ag_tgp_s8_expired_until = 0;
bool     g_ag_tgp_prev_connected  = true;
datetime g_ag_tgp_disc_local      = 0;
datetime g_ag_tgp_disc_server     = 0;
int      g_ag_tgp_prev_block_code = 0;
datetime g_ag_tgp_prev_anchor     = 0;
bool     g_ag_tgp_anchor_seeded   = false;
int      g_ag_tgp_prev_fail_count = 0;
datetime g_ag_tgp_last_s21        = 0;
bool     g_ag_tgp_s22_sent        = false;
bool     g_ag_tgp_s19_lock_sent   = false;
datetime g_ag_tgp_s19_day_anchor  = 0;
bool     g_ag_tgp_s24_sent        = false;
int      g_ag_tgp_prev_write_fail = 0;
bool     g_ag_tgp_s3_sent         = false;
int      g_ag_tgp_dispatch_state  = 0;      // set in OnTimer just before the dispatch
int      g_ag_tgp_dispatch_fails  = 0;
//--- Manual Lockout (ML-17 (A)): the producer's memory of the lockout's model,
//--- read from the globals ManualLockout.mqh keeps, and the lockout's own end
//--- waiting for its outcome, as an expiry waits for S8
bool     g_ag_tgp_prev_ml_active  = false;
datetime g_ag_tgp_prev_ml_end     = 0;
bool     g_ag_tgp_prev_ml_only    = false;  // LOCKED by the lockout alone on the last tick
bool     g_ag_tgp_s25_pending     = false;
datetime g_ag_tgp_s25_end         = 0;
//--- ML-35 (1): set by OnDeinit, true after a chart timeframe or symbol
//--- change, reason 3. An in place re-init keeps it, a fresh image starts it
//--- false, AgTgInitReset leaves it alone, and the producer clears it at the
//--- first start of the init, which it silences: no S1 or S16, and S3 only
//--- as ML-37 allows.
bool     g_ag_tgp_quiet_start     = false;
//--- ML-37: the halt time of the SAFE_HALT whose S3 last reached the queue
//--- file, set by each successful queue write that carried an S3. Kept like
//--- the quiet flag: an in place re-init keeps it, a fresh image starts it at
//--- 0, which announces nothing, and AgTgInitReset leaves it alone.
datetime g_ag_tgp_s3_announced    = 0;
//--- what OnInit found, for the events pushed at its end
int      g_ag_tg_halt_kind        = 0;      // 1 crash loop, 2 persisted from an earlier session
int      g_ag_tg_halt_chain       = 0;
int      g_ag_tg_init_source_mask = 0;      // S16: 1 the state file unexpired, 2 the lock GV unexpired
int      g_ag_tg_init_quarantine  = 0;      // S17 at load: bit 0 state, 1 halt, 2 floor, 3 peak, 4 queue, 5 the lockout's record
bool     g_ag_tg_init_resumed     = false;  // S15
//--- the personal Telegram lock (PTL-1; PTL-5 Q1 (A), Q3 (B), Q4 (A); plan
//--- docs/PLAN_PERSONAL_TELEGRAM_LOCK_2026-11-22.md section 3.2): the intake's
//--- memory, and the outcome AgManualApplyPending captures for the result
double   g_ag_tglock_seen         = 0.0;    // the request value taken as seen; the value at init counts as seen
bool     g_ag_tglock_inflight     = false;  // a Telegram request fills the slot, its result not yet written
long     g_ag_tglock_stamp        = 0;      // T of the request in flight
int      g_ag_ml_apply_outcome    = AG_ML_OK;
int      g_ag_ml_apply_source     = AG_ML_SOURCE_PANEL;
bool     g_ag_ml_apply_extended   = false;

//--- R10, D1f: the two limit inputs are enums whose backing integer is
//--- the value. Every arithmetic read goes through these two accessors,
//--- so no site can read the enum as if it were the double it replaced.
double AgInputPercent()  { return AgDailyLossPercentValue(DailyLossPercent); }
double AgInputCurrency() { return AgDailyLossCurrencyValue(DailyLossCurrency); }

//+------------------------------------------------------------------+
//| Single arming point for the timer, return value checked and      |
//| logged. A timer that silently fails to arm freezes the mutex     |
//| heartbeat, and a frozen mutex heartbeat always reads stale,      |
//| which hands the mutex to every later instance. Never assume.     |
//+------------------------------------------------------------------+
void AgArmTimer()
  {
   g_timer_armed = EventSetTimer(AG_SWEEP_PERIOD_SECONDS);
   if(g_timer_armed)
      AgInfo("timer armed|period=" + (string)AG_SWEEP_PERIOD_SECONDS + "s");
   else
      AgAlertEvent("EventSetTimer FAILED (error " + (string)GetLastError()
                   + "), the guardian cannot run: no evaluation, no sweep, and a frozen mutex heartbeat");
  }

//+------------------------------------------------------------------+
//| Governing numbers as a LIFE-line field group, two states.        |
//| ACTIVE (A6, 4.5): empty until the first completed ACTIVE pass.   |
//| Prefixed DEGRADED| whenever g_ag_degraded holds (Q10 FINAL,      |
//| owner finding 2026-08-09): the numbers are last-known figures    |
//| from before a disconnect, and a reader of the numbers field      |
//| alone, without cross-referencing waiting_on, must not be able    |
//| to mistake them for a fresh, live evaluation.                    |
//| LOCKED (defect 4 of the fix order FINAL of 2026-08-19, owner     |
//| rulings D2D4-3(a), 4(a), 5(a), 6(a) and 7(a) of 2026-09-09, plan |
//| docs/FIXPLAN_PHASE3_DEFECTS_2_4_2026-09-08.md section 3.4): THE  |
//| SNAPSHOT AND ACCOUNT GROUP, built by AgLockedNumbersString in    |
//| Log.mqh from what a lock still makes meaningful. locked_until    |
//| and the two Q6 snapshot fields are the model the window is       |
//| judged by, so they are the governing figures and the live limit  |
//| is not printed. balance is ACCOUNT_BALANCE and floating is       |
//| AgFloating, read here on every tick, the same per tick cost the  |
//| ACTIVE pass already carries. equity is balance plus floating,    |
//| never an ACCOUNT_EQUITY read (D2D4-4(a)). No history walk. The   |
//| DEGRADED| prefix is keyed on g_ag_obs_connected, the Stage 6     |
//| connection sample, read here in a logger and nowhere on a        |
//| decision path (D2D4-6(a)); while disconnected the two platform   |
//| reads return last-known figures and the prefix says so. What the |
//| 2026-08-18 liquidation cost, thirteen positions force closed     |
//| under a LOCKED line carrying not one figure, is what this gives  |
//| back: balance and equity on every LOCKED line, readable from the |
//| journal alone. Nothing here gates, delays or suppresses anything.|
//+------------------------------------------------------------------+
string AgPnlNumbersString()
  {
   if(g_ag_state == AG_STATE_LOCKED)
     {
      double balance  = AccountInfoDouble(ACCOUNT_BALANCE);
      double floating = AgFloating();
      string locked_prefix = g_ag_obs_connected ? "" : "DEGRADED|";
      //--- ENF-17(b): sweep=<open>/<held> appended here, in the EA builder and
      //--- outside AgLockedNumbersString, so the six D2D4 fields and their
      //--- formatter are untouched; the counts are the sweep's own from the
      //--- last pass, one tick behind like every other field on this line.
      return locked_prefix + AgLockedNumbersString(g_ag_locked_until, g_ag_state_limit_snap,
                                                   g_ag_state_base_snap, balance, floating,
                                                   balance + floating)
           + "|sweep=" + (string)AgSweepOpenCount() + "/" + (string)AgSweepHeldCount()
           + (g_ag_ml_active ? AgManualLifeField(g_ag_ml_end) : "");   // ML-16, outside the six D2D4 fields
     }
   if(g_ag_state != AG_STATE_ACTIVE || !g_ag_have_pnl_numbers)
      return "";
   string prefix = g_ag_degraded ? "DEGRADED|" : "";
   return prefix + "anchor=" + TimeToString(g_ag_last_anchor, TIME_DATE | TIME_SECONDS)
        + "|realized=" + DoubleToString(g_ag_last_realized, 2)
        + "|floating=" + DoubleToString(g_ag_last_floating, 2)
        + "|base=" + DoubleToString(g_ag_last_base, 2)
        + "|limit=" + DoubleToString(g_ag_last_limit, 2)
        + "|pnl_vs_limit=" + DoubleToString(g_ag_last_pnl, 2) + " vs -" + DoubleToString(g_ag_last_limit, 2);
  }

//+------------------------------------------------------------------+
//| Chart banner. The last line is state specific: SAFE_HALT names   |
//| the halt and the resume procedure, ACTIVE carries pnl vs limit,  |
//| and LOCKED carries the snapshot limit and the balance (defect 4, |
//| ruling D2D4-8(b) of 2026-09-09), so the on chart record          |
//| matches the journal's LOCKED group. The Phase 1 placeholder now  |
//| survives for SYNCING only.                                       |
//+------------------------------------------------------------------+
void AgRefreshBanner()
  {
   string pnl = "n/a (Phase 1, no ACTIVE pass has completed yet)";
   if(g_ag_state == AG_STATE_SAFE_HALT)
      pnl = "halted: " + g_ag_halt_reason + " (delete " + AgHaltPath() + " to resume)";
   else if(g_ag_state == AG_STATE_ACTIVE && g_ag_have_pnl_numbers)
      pnl = (g_ag_degraded ? "DEGRADED: " : "")
          + DoubleToString(g_ag_last_pnl, 2) + " vs -" + DoubleToString(g_ag_last_limit, 2);
   else if(g_ag_state == AG_STATE_LOCKED)
     {
      pnl = "locked: snapshot limit " + DoubleToString(g_ag_state_limit_snap, 2)
          + ", balance " + DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2);
      //--- SPEC 2 and ENF-11(a), ENF-14(b): the CANNOT_TRADE and CANNOT_FLATTEN
      //--- sub-conditions of LOCKED, on the banner while they hold
      string sweep_sub = AgSweepSubCondition();
      if(sweep_sub != "")
         pnl += ", " + sweep_sub;
     }
   //--- S12 in ACTIVE, local alerting (rulings of 2026-10-20 and 2026-10-21):
   //--- the CANNOT_TRADE sub-condition on the ACTIVE line while a block holds
   if(g_ag_state == AG_STATE_ACTIVE && g_ag_tp_blocked)
      pnl += ", CANNOT_TRADE: " + g_ag_tp_block_name;
   //--- ML-16: while LOCKED with a Manual Lockout, the effective end, and the
   //--- lockout's name while it governs (ML-7)
   string   banner_reason = AgLockReasonName(g_ag_lock_reason);
   datetime banner_until  = g_ag_locked_until;
   if(g_ag_state == AG_STATE_LOCKED && g_ag_ml_active)
     {
      banner_until = AgManualEffectiveEnd(g_ag_locked_until, g_ag_ml_active, g_ag_ml_end);
      if(AgManualGoverns(g_ag_lock_reason != AG_LOCK_NONE, g_ag_locked_until, g_ag_ml_active, g_ag_ml_end))
         banner_reason = AG_MANUAL_REASON_NAME;
     }
   AgBanner(AgStateName(g_ag_state), banner_reason, banner_until, pnl);
  }

//+------------------------------------------------------------------+
//| Is the server clock frozen right now? Ruling THREE's trigger.    |
//| Pure read of the local tick-age measure, no side effects, and it |
//| is never consulted before a breach decision, only after one.     |
//+------------------------------------------------------------------+
bool AgQuoteFrozen()
  {
   if(g_ag_last_tick_local == 0)
      return false;   // nothing observed yet this session: never claim frozen
   return (TimeLocal() - g_ag_last_tick_local) >= AG_QUOTE_FROZEN_SECONDS;
  }

//+------------------------------------------------------------------+
//| BOOT LOCK DERIVATION (Phase 2 Stage 4, design doc item 4, F4).   |
//| Three witnesses, OR'd, STRICTEST WINS.                           |
//|                                                                  |
//| The OR can only ADD a lock, never subtract one. There is no path |
//| here by which a witness UNLOCKS: unlock is exclusively the       |
//| TimeCurrent >= locked_until comparison in AgEvaluateLocked, and  |
//| an absence of derived evidence is never read as a conclusion     |
//| that no lock exists.                                             |
//|                                                                  |
//| Authority order, and why it is not the obvious one. Broker deal  |
//| history is the AUTHORITY because it is server-side and a local-  |
//| machine attacker cannot forge or delete it. The file and the GV  |
//| live entirely on this machine and are locally writable, so they  |
//| are witnesses and accelerators rather than authority: they exist |
//| so a lock is recognized instantly without a full replay, and so  |
//| recognition works even before history stability is established.  |
//|                                                                  |
//| Returns 0 = no lock, 1 = lock, 2 = NOT EVALUABLE. The third is   |
//| the F6 obligation and is why this is not a bool: a failed        |
//| HistorySelect must never be read as "no deals, therefore no      |
//| breach", so it blocks the SYNCING exit for another pass instead  |
//| of licensing an unlock.                                          |
//|                                                                  |
//| Defect 3, shape 1 (ruling 2026-08-20): the four out              |
//| parameters after until_out exist so the caller can persist a Q6  |
//| snapshot when there is no loaded one to preserve. They are the   |
//| values THIS derivation computed and they leave the function      |
//| unread on both NOT EVALUABLE paths, where nothing locks anyway.  |
//| breach_time_out is the DERIVATION INSTANT and not the instant    |
//| the loss crossed the limit, which the ruling requires be         |
//| recorded as such rather than implied by the field's name.        |
//|                                                                  |
//| PK BUILD (rulings PK-1 to PK-15 of 2026-09-28, PK-14             |
//| amended, and the build rulings of the same date). Two server     |
//| side witnesses join the three above, after FILE and GV and       |
//| beside the derived disjuncts. SWEEP (PK-4(c1)): the guardian's   |
//| own AG_SWEEP_MAGIC deals in today's history, sent only while     |
//| LOCKED, fire with the next anchor after the latest such deal and |
//| name AG_LOCK_SWEEP_WITNESS (PK-9(a)). PEAK (PK-3(b1)): realized  |
//| plus floating at or below the day's reconstructed realized high  |
//| water mark less the comparison limit fires as DAILY_BREACH with  |
//| the derived witness's own bounding. Together they re-derive a    |
//| peak path lock with the file and the GV both gone, which the     |
//| loss only disjuncts could not. The OR is unchanged: each only    |
//| adds a lock, and the strictest until wins as before, a tie       |
//| keeping the reason of the witness that fired first.              |
//+------------------------------------------------------------------+
int AgBootDerivation(ENUM_AG_LOCK_REASON &reason_out, datetime &until_out,
                     bool &have_snapshot_out, datetime &breach_time_out,
                     double &limit_out, double &base_out)
  {
   reason_out = AG_LOCK_NONE;
   until_out  = 0;
   //--- Defect 3: initialised here so an early NOT EVALUABLE return leaves
   //--- them defined rather than indeterminate. No lock follows either of
   //--- those returns, so these values are never read on that path.
   have_snapshot_out = false;
   breach_time_out   = 0;
   limit_out         = 0.0;
   base_out          = 0.0;
   datetime now = AgServerNow();
   bool fired   = false;

   //--- WITNESS 1, the state file. AgStateLoad already ran in OnInit and has
   //--- already applied its own corruption policy, so by here the model is
   //--- either a clean load or the CORRUPT_STATE the quarantine branch wrote.
   //--- Fires on locked_until > now rather than on reason != NONE, so an
   //--- expired lock's stale record reads as not-locked with no rewrite.
   if(g_ag_state_reason != AG_LOCK_NONE && g_ag_state_locked_until > now)
     {
      datetime u = AgLockedUntilFromWitness(g_ag_state_locked_until);
      AgInfo("boot witness FILE fired|reason=" + AgLockReasonName(g_ag_state_reason)
             + "|raw=" + TimeToString(g_ag_state_locked_until, TIME_DATE | TIME_SECONDS)
             + "|bounded=" + TimeToString(u, TIME_DATE | TIME_SECONDS));
      fired      = true;
      until_out  = u;
      reason_out = g_ag_state_reason;
     }

   //--- WITNESS 2, the GV mirror. Bare timestamp, no reason, so DAILY_BREACH.
   double gv_raw = 0.0;
   if(GlobalVariableGet(AgGvLock(), gv_raw) && (datetime)(long)gv_raw > now)
     {
      datetime u = AgLockedUntilFromWitness((datetime)(long)gv_raw);
      AgInfo("boot witness GV fired|raw=" + TimeToString((datetime)(long)gv_raw, TIME_DATE | TIME_SECONDS)
             + "|bounded=" + TimeToString(u, TIME_DATE | TIME_SECONDS));
      if(!fired || u > until_out)   // strictest wins
        {
         until_out  = u;
         reason_out = AG_LOCK_DAILY_BREACH;
        }
      fired = true;
     }

   //--- WITNESS 3, derived from broker history. The authority.
   //--- Anchor is computed directly and NOT through the Q8 latch: the latch
   //--- is seeded on the first ACTIVE evaluation pass and moving that here
   //--- would change when Phase 1's seeding happens for no gain, while
   //--- AgLatchFloor correctly contributes nothing while unseeded.
   datetime anchor = AgDayAnchor(now);
   bool ok = true;
   double running_min = 0.0;
   //--- PK build: the fold called directly, one walk for every history
   //--- witness, so realized and running_min are the figures the frozen
   //--- AgRealizedFold forwards and the same walk also yields the running
   //--- maximum (PEAK) and the latest AG_SWEEP_MAGIC deal (SWEEP).
   double   running_max  = 0.0;
   ulong    max_ticket   = 0;
   datetime max_time     = 0;
   datetime sweep_time   = 0;
   ulong    sweep_ticket = 0;
   double realized = AgRealizedRunFold(anchor, ok, running_min, running_max, max_ticket,
                                       max_time, sweep_time, sweep_ticket);
   if(!ok)
     {
      AgWarn("boot derivation NOT EVALUABLE: the replay's HistorySelect failed,"
             " which is never read as zero deals (F6); staying in SYNCING this pass");
      return 2;
     }
   double base = AgDayBase(anchor, ok);
   if(!ok)
     {
      AgWarn("boot derivation NOT EVALUABLE: the day-base read failed;"
             " staying in SYNCING this pass");
      return 2;
     }

   //--- Q6 as clarified 2026-07-30: a valid unexpired DAILY_BREACH snapshot
   //--- governs the comparison. With no snapshot to apply it to, the rule has
   //--- nothing to govern and the comparison falls back to the LIVE limit.
   //--- That fallback is what makes file plus GV deletion ALONE, inputs
   //--- untouched, fully defended by history: the live limit equals the
   //--- original when nothing was tampered with. Deletion COMBINED with input
   //--- inflation is the accepted residual and is not closed here.
   //--- THE CASCADE, three tiers in this order: snapshot, then floor, then
   //--- live. Tier 2 is the ratchet fold-in ratified 2026-08-18: with no
   //--- snapshot to apply, a valid SAME-DAY floor still tightens the
   //--- comparison, which is what stops file-plus-GV deletion from also
   //--- discarding the day's accumulated tightening. A floor from a prior day
   //--- is stale and AgFloorEffectiveLimit declines it.
   bool   have_snapshot = (g_ag_state_reason == AG_LOCK_DAILY_BREACH
                           && g_ag_state_locked_until > now
                           && g_ag_state_limit_snap > 0.0);
   double live_limit = AgLimitCurrency(base, AgInputPercent(), AgInputCurrency());
   double limit_cmp;
   if(have_snapshot)
      limit_cmp = g_ag_state_limit_snap;                          // tier 1
   else
      limit_cmp = AgFloorEffectiveLimit(live_limit, anchor);      // tier 2, else tier 3

   //--- Defect 3, shape 1: hand the caller what this pass computed, so a lock
   //--- entered with NO loaded snapshot can persist a real one instead of the
   //--- default-constructed zeros. The values are published unconditionally
   //--- rather than only when a witness fires, because the caller decides on
   //--- have_snapshot and not on which witness won, and publishing here keeps
   //--- that decision at one site. limit_out is the ENFORCED limit, the same
   //--- limit_cmp the disjuncts below compare against, which is what Q6 means
   //--- by the snapshot and what the ratchet ruling of 2026-08-18 requires:
   //--- snapshotting the raw live value instead would loosen the locked
   //--- window by exactly the amount the floor was holding back.
   have_snapshot_out = have_snapshot;
   limit_out         = limit_cmp;
   base_out          = base;
   breach_time_out   = now;

   double floating = AgFloating();
   bool disjunct_live   = (realized + floating <= -limit_cmp + AG_PNL_EPSILON);
   bool disjunct_replay = (running_min        <= -limit_cmp + AG_PNL_EPSILON);
   if(disjunct_live || disjunct_replay)
     {
      //--- A value the guardian computes for itself: floor only, no clamp.
      datetime u = AgApplyLatchFloor(AgNextDayAnchor(now));
      AgInfo("boot witness DERIVED fired|live=" + (disjunct_live ? "1" : "0")
             + "|replay=" + (disjunct_replay ? "1" : "0")
             + "|realized=" + DoubleToString(realized, 2)
             + "|floating=" + DoubleToString(floating, 2)
             + "|running_min=" + DoubleToString(running_min, 2)
             + "|limit_cmp=" + DoubleToString(limit_cmp, 2)
             + "|tier=" + (have_snapshot ? "snapshot"
                                          : (limit_cmp < live_limit ? "floor" : "live"))
             + "|bounded=" + TimeToString(u, TIME_DATE | TIME_SECONDS));
      if(!fired || u > until_out)   // strictest wins
        {
         until_out  = u;
         reason_out = AG_LOCK_DAILY_BREACH;
        }
      fired = true;
     }

   //--- THE SWEEP WITNESS (PK-1(c), PK-4(c1), PK-9(a), PK-10(a)). Every close
   //--- the sweep sends carries AG_SWEEP_MAGIC and is sent only while LOCKED,
   //--- so such a deal in today's server history is a lock today that no
   //--- local deletion can erase. The fold above reports the latest one.
   if(sweep_time > 0)
     {
      datetime u = AgSweepWitnessUntil(sweep_time);
      AgInfo("boot witness SWEEP fired|magic=" + (string)AG_SWEEP_MAGIC
             + "|deal=" + (string)sweep_ticket
             + "|deal_time=" + TimeToString(sweep_time, TIME_DATE | TIME_SECONDS)
             + "|bounded=" + TimeToString(u, TIME_DATE | TIME_SECONDS));
      if(!fired || u > until_out)   // strictest wins
        {
         until_out  = u;
         reason_out = AG_LOCK_SWEEP_WITNESS;
        }
      fired = true;
     }

   //--- THE PEAK WITNESS (PK-1(b), PK-3(b1), PK-10(a)), the live peak
   //--- disjunct beside the two above: realized plus floating against the
   //--- day's reconstructed realized high water mark less limit_cmp, fired
   //--- as DAILY_BREACH with the derived witness's own bounding.
   bool disjunct_peak_live = AgPeakLiveDisjunct(realized, floating, running_max, limit_cmp);
   if(disjunct_peak_live)
     {
      //--- A value the guardian computes for itself: floor only, no clamp.
      datetime u = AgApplyLatchFloor(AgNextDayAnchor(now));
      AgInfo("boot witness PEAK fired|running_max=" + DoubleToString(running_max, 2)
             + "|pnl=" + DoubleToString(realized + floating, 2)
             + "|bounded=" + TimeToString(u, TIME_DATE | TIME_SECONDS));
      if(!fired || u > until_out)   // strictest wins
        {
         until_out  = u;
         reason_out = AG_LOCK_DAILY_BREACH;
        }
      fired = true;
     }

   //--- STRICTEST WINS on the duration, and CORRUPT_STATE wins the reason
   //--- when the file witness reaches the same instant: it is the more
   //--- serious finding and it is the one that says the record cannot be
   //--- trusted, which a DAILY_BREACH label would hide.
   if(fired && g_ag_state_reason == AG_LOCK_CORRUPT_STATE
      && g_ag_state_locked_until > now
      && AgLockedUntilFromWitness(g_ag_state_locked_until) >= until_out)
      reason_out = AG_LOCK_CORRUPT_STATE;

   return fired ? 1 : 0;
  }

//+------------------------------------------------------------------+
//| Declare the lock. Q6 (FINAL): limit and base are snapshotted     |
//| here and the locked window is judged by that snapshot, never by  |
//| live inputs. ENFORCEMENT (rulings ENF-1 to ENF-29 of             |
//| 2026-09-16, FINAL): the interim posture of 2026-08-18, ruling    |
//| TWO, is SUPERSEDED in its no-order clause and in that clause    |
//| only. This function still sends nothing itself: it locks, and    |
//| the sweep in Sweep.mqh runs from the first LOCKED dispatch of    |
//| the next timer tick (ENF-1(b), ENF-21(a)), flattening every      |
//| position and deleting every pending order on the account. The   |
//| ALERT names the counts the sweep is about to act on, read from   |
//| one enumeration before the transition (ENF-18(a)), and the sweep |
//| state is reset at the transition so every lock episode starts   |
//| its schedule from zero.                                          |
//+------------------------------------------------------------------+
void AgDeclareLock(const datetime breach_time, const double limit, const double base,
                   const double pnl, const double realized, const double floating)
  {
   bool     frozen = AgQuoteFrozen();
   datetime until  = AgLockedUntilComputed(breach_time, frozen);

   g_ag_lock_reason      = AG_LOCK_DAILY_BREACH;
   g_ag_locked_until     = until;
   g_ag_locked_in_percent  = AgInputPercent();
   g_ag_locked_in_currency = AgInputCurrency();
   g_ag_lock_inputs_captured = true;

   AgStateSetBreach(until, breach_time, limit, base);
   if(!AgStateSave())
      AgAlertEvent("LOCK DECLARED BUT THE STATE FILE WAS NOT WRITTEN: the lock holds in memory"
                   " for this session and will not survive a restart from the file witness");

   AgInfo("breach arithmetic|realized=" + DoubleToString(realized, 2)
          + "|floating=" + DoubleToString(floating, 2) + "|base=" + DoubleToString(base, 2)
          + "|limit=" + DoubleToString(limit, 2) + "|pnl=" + DoubleToString(pnl, 2));
   AgInfo("lock bounds|breach_time=" + TimeToString(breach_time, TIME_DATE | TIME_SECONDS)
          + "|quote_frozen=" + (frozen ? "1" : "0")
          + "|latch_floor=" + TimeToString(AgNextDayAnchor(g_ag_high_anchor), TIME_DATE | TIME_SECONDS)
          + "|locked_until=" + TimeToString(until, TIME_DATE | TIME_SECONDS));

   //--- ENF-18(a): the counts the sweep is about to act on, one enumeration
   //--- before the transition; the pending count comes from Sweep.mqh, the
   //--- only file that enumerates orders.
   int sweep_positions = PositionsTotal();
   int sweep_pendings  = AgSweepCountPendings();
   AgTransition(AG_STATE_LOCKED, "DAILY_BREACH",
                "pnl=" + DoubleToString(pnl, 2) + "|limit=" + DoubleToString(limit, 2)
                + "|locked_until=" + TimeToString(until, TIME_DATE | TIME_SECONDS));
   AgSweepReset();
   AgAlertEvent("DAILY_BREACH: account LOCKED until "
                + TimeToString(until, TIME_DATE | TIME_SECONDS)
                + " (pnl=" + DoubleToString(pnl, 2) + " limit=" + DoubleToString(limit, 2)
                + "). Flattening " + (string)sweep_positions + " positions and deleting "
                + (string)sweep_pendings + " pending orders.");
   g_ag_dynamic_waiting_on = "";
  }

//+------------------------------------------------------------------+
//| Enter LOCKED from the boot derivation rather than from a breach  |
//| this session saw. Separate from AgDeclareLock because the        |
//| provenance of the snapshot differs: there, a live computation    |
//| produced it; here it is either preserved from the file or        |
//| supplied by the replay that has just run.                        |
//|                                                                  |
//| The bounded locked_until IS persisted, including when the lock   |
//| came from the derived witness with the file silent, so the next  |
//| boot recognizes it without a second full replay. That write is   |
//| legitimate under never-loaded-never-written because AgStateLoad  |
//| ran in OnInit.                                                   |
//|                                                                  |
//| DEFECT 3, SHAPE 1 (ruling 2026-08-20). This used to pass         |
//| the EXISTING model values back into AgStateSetBreach, which is   |
//| right when the FILE witness loaded them and wrong when only the  |
//| DERIVED witness fired: the model is then default-constructed, so |
//| it persisted breach_time 0 and both snapshots 0.00000000 while   |
//| the derivation that had just computed the real numbers threw     |
//| them away. The rule is NOT a blanket overwrite, and that is the  |
//| whole of the fix: a LOADED snapshot still governs and is         |
//| preserved untouched, per Q6 (FINAL), and the derivation's own    |
//| values are written ONLY when have_snapshot is false, which is    |
//| exactly the case Q6 has nothing to govern. derived_breach_time   |
//| is the DERIVATION INSTANT, not the instant the loss crossed the  |
//| limit; the ruling of 2026-08-20 requires that be recorded as     |
//| such; it is recorded in the decision log, the fix plan, and by   |
//| the journal, where this path is preceded by a "boot witness      |
//| DERIVED fired" line and the ACTIVE path by "breach arithmetic".  |
//| The state file carries no marker of its own and gains no field:  |
//| the format stays frozen, per the third ruling of 2026-08-20.     |
//+------------------------------------------------------------------+
void AgEnterLockFromBoot(const ENUM_AG_LOCK_REASON reason, const datetime until,
                         const bool have_snapshot, const datetime derived_breach_time,
                         const double derived_limit, const double derived_base)
  {
   g_ag_lock_reason  = reason;
   g_ag_locked_until = until;

   //--- Seed the Q6 input witness from the live inputs, per the note the
   //--- Stage 3 entry left for this stage: without it the first LOCKED pass
   //--- would compare live inputs against a default-constructed 0.0 and warn
   //--- about a change nobody made.
   g_ag_locked_in_percent    = AgInputPercent();
   g_ag_locked_in_currency   = AgInputCurrency();
   g_ag_lock_inputs_captured = true;

   if(reason == AG_LOCK_CORRUPT_STATE)
      //--- Untouched by defect 3 and deliberately so: AgStateSetCorrupt zeroes
      //--- all three fields, because a CORRUPT_STATE lock has no trustworthy
      //--- snapshot and claiming one would be worse than admitting none.
      AgStateSetCorrupt(until);
   else if(have_snapshot)
      //--- Q6 (FINAL): a valid loaded snapshot governs the locked window
      //--- unconditionally and is preserved byte for byte. Only locked_until
      //--- moves. Writing the derivation's values here instead would be the
      //--- substitution Q6 forbids, which is why this is not a blanket
      //--- overwrite of all three fields.
      AgStateSetBreach(until, g_ag_state_breach_time, g_ag_state_limit_snap, g_ag_state_base_snap);
   else
      //--- No snapshot to preserve, so Q6's rule has nothing to govern and the
      //--- derivation's own freshly computed values are the best record there
      //--- is. This is the defect 3 fix: the zeros that used to land here are
      //--- what made have_snapshot false on every later boot for this lock,
      //--- putting tier 1 of the cascade permanently out of reach.
      AgStateSetBreach(until, derived_breach_time, derived_limit, derived_base);
   //--- PK-9(a): AgStateSetBreach writes DAILY_BREACH, so a lock the sweep
   //--- witness supplied has its own reason set after it, and the file
   //--- carries it in the existing int-valued L field with no format change.
   if(reason == AG_LOCK_SWEEP_WITNESS)
      g_ag_state_reason = AG_LOCK_SWEEP_WITNESS;
   if(!AgStateSave())
      AgWarn("boot-derived lock was NOT persisted; it holds in memory for this session");

   //--- ENF-18(a) and ENF-21(a): the counts the sweep is about to act on from
   //--- the first LOCKED dispatch after this transition, one enumeration
   //--- before it; the boot ALERT keeps its own head, since this path has no
   //--- pnl to print and its reason may be CORRUPT_STATE.
   int sweep_positions = PositionsTotal();
   int sweep_pendings  = AgSweepCountPendings();
   AgTransition(AG_STATE_LOCKED, "boot derivation: " + AgLockReasonName(reason),
                "locked_until=" + TimeToString(until, TIME_DATE | TIME_SECONDS));
   AgSweepReset();
   AgAlertEvent("LOCKED at boot by derivation (" + AgLockReasonName(reason) + ") until "
                + TimeToString(until, TIME_DATE | TIME_SECONDS)
                + ". Flattening " + (string)sweep_positions + " positions and deleting "
                + (string)sweep_pendings + " pending orders.");
   g_ag_dynamic_waiting_on = "";
  }

//+------------------------------------------------------------------+
//| MANUAL LOCKOUT, rulings ML-1 to ML-27 of 2026-10-22. The second  |
//| lock component's decisions, all in OnTimer (F13): the request    |
//| the panel recorded, applied after the state dispatch; the        |
//| lockout's boot witness at the SYNCING exit; its own end, before  |
//| AgEvaluateLocked on every LOCKED tick. None of these writes      |
//| locked_until, the lock reason or the state file (ML-9). The      |
//| sweep runs unchanged on every LOCKED tick, whatever holds it.    |
//+------------------------------------------------------------------+

//--- ML-12 (A): who may engage or extend. why is the refusal name of the
//--- journal, detail the panel's own words. TERMINAL_CONNECTED is read here
//--- fresh, never through an observability global (question SIX).
bool AgManualEligibility(string &why, string &detail)
  {
   why    = AgManualRefuseName(AG_ML_STATE);
   detail = "";
   if(!g_ag_ml_loaded)
     {
      why    = AgManualRefuseName(AG_ML_NOT_LOADED);
      detail = why;
      return false;
     }
   if(!(bool)TerminalInfoInteger(TERMINAL_CONNECTED))
     {
      detail = "disconnected";
      return false;
     }
   if(g_ag_state == AG_STATE_LOCKED)
      return true;
   if(g_ag_state == AG_STATE_ACTIVE && !g_ag_resyncing)
      return true;
   detail = (g_ag_state == AG_STATE_ACTIVE) ? "reconnecting" : AgStateName(g_ag_state);
   return false;
  }

//--- the effective end while LOCKED, 0 in every other state (ML-7, ML-10)
datetime AgManualCurrentEnd()
  {
   if(g_ag_state != AG_STATE_LOCKED)
      return 0;
   return AgManualEffectiveEnd(g_ag_locked_until, g_ag_ml_active, g_ag_ml_end);
  }

//--- the one request the panel recorded, applied right after the state
//--- dispatch. Q9: while ACTIVE holds a deferred breach the request waits one
//--- tick, so the breach is declared first and the request then meets it.
//--- Every check is taken again here, against the confirmation instant.
void AgManualApplyPending()
  {
   if(!g_ag_panel_request.pending)
      return;
   if(g_ag_state == AG_STATE_ACTIVE && g_ag_breach_deferred_once)
      return;
   AgManualRequest r = g_ag_panel_request;
   g_ag_panel_request.pending = false;
   datetime now     = AgServerNow();
   string   why     = "";
   string   detail  = "";
   int      outcome = AG_ML_OK;
   if(!AgManualEligibility(why, detail))
      outcome = g_ag_ml_loaded ? AG_ML_STATE : AG_ML_NOT_LOADED;
   else
     {
      outcome = AgManualCheckEnd(r.clicked, r.end, r.form, AgManualCurrentEnd());
      if(outcome == AG_ML_OK && r.end <= now)
         outcome = AG_ML_TOO_SOON;
     }
   if(outcome != AG_ML_OK)
     {
      AgInfo(AgManualRefusedLine(AgManualRefuseName(outcome), "apply", AgStateName(g_ag_state),
                                 r.form, r.end, now));
      g_ag_ml_apply_outcome = outcome; g_ag_ml_apply_source = r.source;
      AgPanelApplied(false, AgManualRefuseName(outcome));
      return;
     }
   bool     from_active = (g_ag_state == AG_STATE_ACTIVE);
   datetime from_end    = g_ag_ml_end;
   if(!g_ag_ml_active)
      g_ag_ml_first_engaged = r.clicked;
   g_ag_ml_active  = true;
   g_ag_ml_engaged = r.clicked;
   g_ag_ml_end     = r.end;
   g_ag_ml_form    = r.form;
   g_ag_ml_minutes = r.minutes;
   AgManualSave();   // a failed write is loud in AgAtomicWrite and reported by S17
   GlobalVariableSet(AgGvManual(), (double)(long)g_ag_ml_end);
   GlobalVariablesFlush();
   if(from_active)
     {
      //--- D4a, the Q6 input witness, seeded as at every lock entry
      g_ag_locked_in_percent    = AgInputPercent();
      g_ag_locked_in_currency   = AgInputCurrency();
      g_ag_lock_inputs_captured = true;
      //--- ENF-18(a): the counts the sweep is about to act on, one enumeration
      //--- before the transition; the sweep starts on the next LOCKED dispatch
      int positions = PositionsTotal();
      int pendings  = AgSweepCountPendings();
      AgInfo(AgManualEngagedLine(r.form, r.minutes, r.clicked, r.end, AgNextDayAnchor(r.clicked),
                                 positions, pendings));
      AgTransition(AG_STATE_LOCKED, AG_MANUAL_REASON_NAME, AgManualEndField(r.end));
      AgSweepReset();
      AgAlertEvent(AgManualEngageAlert(r.end, positions, pendings));
      g_ag_dynamic_waiting_on = "";
     }
   else
     {
      AgInfo(AgManualExtendedLine(from_end, r.end, r.form, r.minutes, r.clicked));
      AgAlertEvent(AgManualExtendAlert(r.end));
     }
   g_ag_ml_apply_outcome = AG_ML_OK; g_ag_ml_apply_source = r.source; g_ag_ml_apply_extended = !from_active;
   AgPanelApplied(true, "");
  }

//+------------------------------------------------------------------+
//| THE PERSONAL TELEGRAM LOCK (PTL-1, PTL-5, PTL-6; plan            |
//| docs/PLAN_PERSONAL_TELEGRAM_LOCK_2026-11-22.md sections 3 and    |
//| 16). The alerts service writes one request number at a Lock      |
//| press; the EA takes it here once a second, with the panel's own  |
//| eligibility and extend gate, and fills the panel's one request   |
//| slot, which AgManualApplyPending applies after the dispatch like |
//| a click. Nothing here writes the lockout's model, the loss lock, |
//| the state or a transition, and nothing here reaches the trade    |
//| API. The one write is the result number for the service.         |
//+------------------------------------------------------------------+
//--- the journal name of a refusal code of 16.2
string AgTgLockRefuseName(const int code)
  {
   if(code == AG_TGLOCK_RES_TOO_OLD)
      return "request older than 15 s";
   if(code == AG_TGLOCK_RES_DAY_MOVED)
      return "the daily anchor moved since the review";
   if(code == AG_TGLOCK_RES_PANEL)
      return "a panel request is pending";
   return AgManualRefuseName(code - AG_TGLOCK_RES_REFUSED);
  }

//--- the result for the service, R = T * 100 + C (16.2), at its one site
void AgTgLockResultSet(const long stamp, const int code)
  {
   GlobalVariableSet(AgGvTgLockRes(g_ag_login), (double)AgTgLockResPack(stamp, code));
   GlobalVariablesFlush();
  }

//--- a refusal at the intake: its journal line and its result
void AgTgLockRefuse(const long stamp, const int code, const int form, const datetime end, const datetime now)
  {
   AgInfo(AgManualRefusedLine(AgTgLockRefuseName(code), "telegram", AgStateName(g_ag_state), form, end, now));
   AgTgLockResultSet(stamp, code);
  }

//--- OnTimer, after AgPanelRefresh and before the SAFE_HALT return (3.2 step
//--- 7). The value is taken once: a value equal to the one seen is ignored,
//--- any other is new. The checks run in the order of the plan, the age on
//--- the computer's local clock being the one check of PTL-6 Q3, which can
//--- only refuse; the end is computed here from the server time of this
//--- tick, the confirmation instant of a Telegram request (PTL-6 Q2).
void AgTgLockIntake(const bool ml_eligible, const bool ml_locked, const string ml_ext_why)
  {
   double v = 0.0;
   if(!GlobalVariableGet(AgGvTgLockReq(g_ag_login), v))
      return;
   if(!AgTgLockIsNew(v, g_ag_tglock_seen))
      return;
   g_ag_tglock_seen = v;
   long     t       = 0;
   int      form    = 0;
   int      p       = 0;
   datetime now     = AgServerNow();
   if(!AgTgLockValid(v, t, form, p))
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_REFUSED + AG_ML_INPUT, AG_ML_FORM_NONE, 0, now);
      return;
     }
   if(!AgTgLockAgeOk((long)TimeLocal(), t))
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_TOO_OLD, form, 0, now);
      return;
     }
   if(!ml_eligible)
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_REFUSED + (g_ag_ml_loaded ? AG_ML_STATE : AG_ML_NOT_LOADED), form, 0, now);
      return;
     }
   if(ml_locked && ml_ext_why != "")
     {
      int gate = (ml_ext_why == AgManualRefuseName(AG_ML_NOT_LATER)) ? AG_ML_NOT_LATER : AG_ML_PAST_ANCHOR;
      AgTgLockRefuse(t, AG_TGLOCK_RES_REFUSED + gate, form, 0, now);
      return;
     }
   if(form == AG_TGLOCK_FORM_END_OF_DAY && AgTgLockDayNumber(now) != p)
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_DAY_MOVED, form, 0, now);
      return;
     }
   if(g_ag_panel_request.pending)
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_PANEL, form, 0, now);
      return;
     }
   int      minutes = (form == AG_TGLOCK_FORM_DURATION) ? p : 0;
   datetime end     = AgManualEndFor(now, form, minutes, 0, 0);
   int      outcome = AgManualCheckEnd(now, end, form, AgManualCurrentEnd());
   if(outcome != AG_ML_OK)
     {
      AgTgLockRefuse(t, AG_TGLOCK_RES_REFUSED + outcome, form, end, now);
      return;
     }
   g_ag_panel_request.pending = true;
   g_ag_panel_request.form    = form;
   g_ag_panel_request.minutes = minutes;
   g_ag_panel_request.clicked = now;
   g_ag_panel_request.end     = end;
   g_ag_panel_request.source  = AG_ML_SOURCE_TELEGRAM;
   g_ag_panel_request.stamp   = t;
   g_ag_tglock_inflight = true;
   g_ag_tglock_stamp    = t;
   AgInfo(AgManualTelegramLine(t, form, minutes, end, now));
  }

//--- right after AgManualApplyPending: once the slot no longer holds the
//--- request in flight, its outcome goes back to the service; a request the
//--- panel put in the slot meanwhile reads as the panel's (16.2, code 33)
void AgTgLockAfterApply()
  {
   if(!g_ag_tglock_inflight || g_ag_panel_request.pending)
      return;
   int code = AG_TGLOCK_RES_PANEL;
   if(g_ag_ml_apply_source == AG_ML_SOURCE_TELEGRAM)
     {
      if(g_ag_ml_apply_outcome == AG_ML_OK)
         code = g_ag_ml_apply_extended ? AG_TGLOCK_RES_EXTENDED : AG_TGLOCK_RES_ENGAGED;
      else
         code = AG_TGLOCK_RES_REFUSED + g_ag_ml_apply_outcome;
     }
   AgTgLockResultSet(g_ag_tglock_stamp, code);
   g_ag_tglock_inflight = false;
  }

//--- ML-18, ML-19: the lockout's boot witness at the SYNCING exit. The record
//--- as loaded in OnInit and the AG_MANUAL mirror read now; the later end
//--- governs, cut to the next anchor of now with no floor after it (ML-9). A
//--- mirror alone, a later mirror or a cut end becomes the model, confirmed
//--- now, and the record is written to match. Returns whether a lockout holds.
bool AgManualBootFire(datetime &end_out)
  {
   end_out = 0;
   datetime now    = AgServerNow();
   double   gv_raw = 0.0;
   datetime gv_end = 0;
   if(GlobalVariableGet(AgGvManual(), gv_raw))
      gv_end = (datetime)(long)gv_raw;
   int  source = 0;
   bool fired  = AgManualBootWitness(now, g_ag_ml_active, g_ag_ml_end, gv_end, end_out, source);
   if(!fired)
     {
      g_ag_ml_active = false;   // an ended record stays on disk as written, inert
      return false;
     }
   AgInfo(AgManualBootFiredLine(source, g_ag_ml_active ? g_ag_ml_end : (datetime)0, gv_end, end_out));
   if(!g_ag_ml_active || end_out != g_ag_ml_end)
     {
      g_ag_ml_active        = true;
      g_ag_ml_first_engaged = now;
      g_ag_ml_engaged       = now;
      g_ag_ml_end           = end_out;
      AgManualSave();
     }
   return true;
  }

//--- a lockout alone at the SYNCING exit: the fourth LOCKED entry, beside
//--- AgDeclareLock, AgEnterLockFromBoot and AgManualApplyPending. It never
//--- touches the state model (ML-9).
void AgEnterManualLockFromBoot(const datetime end)
  {
   g_ag_locked_in_percent    = AgInputPercent();
   g_ag_locked_in_currency   = AgInputCurrency();
   g_ag_lock_inputs_captured = true;
   int sweep_positions = PositionsTotal();
   int sweep_pendings  = AgSweepCountPendings();
   AgTransition(AG_STATE_LOCKED, "boot derivation: " + AG_MANUAL_REASON_NAME, AgManualEndField(end));
   AgSweepReset();
   AgAlertEvent(AgManualBootAlert(end, sweep_positions, sweep_pendings));
   g_ag_dynamic_waiting_on = "";
  }

//--- a lockout and a loss lock at the SYNCING exit together: the loss lock
//--- entered unchanged, the lockout held beside it, the later end governing
void AgManualHoldWithBootLock(const datetime end)
  {
   AgInfo(AgManualHoldsLine(end, g_ag_locked_until,
                            AgManualGoverns(g_ag_lock_reason != AG_LOCK_NONE, g_ag_locked_until, true, end)));
  }

//--- ML-6, ML-7: the lockout's own end, before AgEvaluateLocked on every
//--- LOCKED tick. Ended while a loss lock still holds: the lockout goes and
//--- the loss lock stays. Ended with nothing else holding: journaled here,
//--- released by AgEvaluateLocked on this same tick, the model cleared after.
void AgManualLockedPass()
  {
   if(!g_ag_ml_active)
      return;
   datetime now = AgServerNow();
   if(now < g_ag_ml_end)
      return;
   if(now < g_ag_locked_until)
     {
      AgInfo(AgManualEndedUnderLossLine(g_ag_ml_end, g_ag_locked_until, now));
      g_ag_ml_active = false;
      return;
     }
   AgInfo(AgManualExpiredLine(g_ag_ml_end, now));
  }

//--- the tick AgEvaluateLocked released the account: the lockout's model goes
//--- with it; the record stays on disk as written, inert, its end passed
void AgManualAfterExpiry()
  {
   if(g_ag_ml_active && AgServerNow() >= g_ag_ml_end)
      g_ag_ml_active = false;
  }

//--- ML-18 (A): the record read back at the LIFE cadence while a lockout holds
void AgManualHeal()
  {
   if(!g_ag_ml_active || !g_ag_ml_loaded || g_timer_ticks % AG_LIFE_INTERVAL_SECONDS != 0)
      return;
   AgManualHealRecord();
  }

//+------------------------------------------------------------------+
//| LOCKED-state dispatch. EXPIRY IS THE ONLY UNLOCK PATH and the    |
//| comparison is TimeCurrent >= locked_until, per Q7 (FINAL) which  |
//| makes TimeCurrent the only permitted clock in an expiry          |
//| decision. Nothing else here may leave LOCKED: no input, no       |
//| absence of evidence, no reconnect, no operator convenience.      |
//|                                                                  |
//| A frozen or backward-stepping clock therefore DELAYS an unlock,  |
//| which errs locked and needs no special case. The Friday breach   |
//| that outlives its computed expiry by about 48 hours across the   |
//| weekend freeze is that behaviour working, not a defect.          |
//|                                                                  |
//| EXPIRY ENTERS SYNCING, NOT ACTIVE (defect 1, shape A, owner      |
//| ruling 2026-08-20). The unlock itself is unchanged: the same     |
//| comparison on the same clock decides it. What changes is the     |
//| destination, so the first pass eligible to declare a breach is   |
//| preceded by the same history-stability discipline every cold     |
//| boot already runs. The defect this closes: g_ag_resyncing is     |
//| written only inside AgEvaluateActive, which does not run while   |
//| LOCKED, so a disconnect or a frozen quote straddling the expiry  |
//| left the Q10 coherence gate unarmed and the first post-expiry    |
//| pass took no stability check at all. Routing through SYNCING is  |
//| unconditional, so it covers BOTH straddle routes, the            |
//| disconnect and the frozen quote while connected, without         |
//| inspecting either and without gating on quote freshness, which   |
//| the stale quote ruling of 2026-08-18 (FINAL) forbids.            |
//| Plan: docs/FIXPLAN_PHASE3_DEFECT1_2026-08-19.md, section Shape A.|
//+------------------------------------------------------------------+
void AgEvaluateLocked()
  {
   //--- Q6: an input change while locked is logged loudly. The snapshot
   //--- still governs and nothing about enforcement moves; this is a
   //--- witness, not a control path.
   if(g_ag_lock_inputs_captured
      && (AgInputPercent() != g_ag_locked_in_percent || AgInputCurrency() != g_ag_locked_in_currency))
     {
      datetime now_local = TimeLocal();
      if(g_ag_last_inputchg_warn == 0
         || now_local - g_ag_last_inputchg_warn >= AG_LIFE_INTERVAL_SECONDS)
        {
         AgWarn("input changed while LOCKED and is being IGNORED (Q6): percent "
                + DoubleToString(g_ag_locked_in_percent, 2) + "->" + DoubleToString(AgInputPercent(), 2)
                + ", currency " + DoubleToString(g_ag_locked_in_currency, 2) + "->"
                + DoubleToString(AgInputCurrency(), 2)
                + "; the locked window is judged by the breach snapshot limit="
                + DoubleToString(g_ag_state_limit_snap, 2) + " base="
                + DoubleToString(g_ag_state_base_snap, 2));
         g_ag_last_inputchg_warn = now_local;
        }
     }

   datetime now_server = AgServerNow();
   datetime lock_end   = AgManualEffectiveEnd(g_ag_locked_until, g_ag_ml_active, g_ag_ml_end);   // ML-7
   if(now_server >= lock_end)
     {
      AgInfo("lock expired|locked_until=" + TimeToString(lock_end, TIME_DATE | TIME_SECONDS)
             + "|server=" + TimeToString(now_server, TIME_DATE | TIME_SECONDS));
      g_ag_lock_reason  = AG_LOCK_NONE;
      g_ag_locked_until = 0;
      AgStateResetModel();
      if(!AgStateSave())
         AgWarn("lock expiry was NOT persisted: the state file still names the expired lock,"
                " which is self-correcting on read since a past locked_until reads as not-locked");
      //--- Re-entering the state machine re-derives everything from history;
      //--- nothing is carried across the boundary. The Q9 baseline is
      //--- deliberately reset so the first ACTIVE pass cannot inherit a stale
      //--- deal count.
      g_ag_last_deal_count      = -1;
      g_ag_breach_deferred_once = false;
      //--- Defect 1, shape A: the stability counter MUST be reset here, and
      //--- this is why the destination change is not a one-word edit.
      //--- g_ag_stable_polls and g_ag_last_history_total are advanced only
      //--- inside AgHistoryStable, which runs in SYNCING and in the Q10
      //--- RESYNC gate and therefore never once while LOCKED, so they still
      //--- hold whatever the last SYNCING occupancy left them at. Entering
      //--- SYNCING without this reset, on an account whose deal count has
      //--- not moved since, takes AgHistoryStable's count-unchanged branch
      //--- and increments straight past AG_HISTORY_STABLE_POLLS on the FIRST
      //--- poll, leaving SYNCING on the very tick it was entered and buying
      //--- none of the discipline this fix exists for. The two assignments
      //--- are exactly Pnl.mqh's own disconnect reset, so the semantics are
      //--- borrowed from the file that owns these globals, not invented.
      g_ag_stable_polls       = 0;
      g_ag_last_history_total = -1;
      AgTransition(AG_STATE_SYNCING, "lock expired",
                   "history stability required before the first post-expiry"
                   " breach decision|polls=0/" + (string)AG_HISTORY_STABLE_POLLS);
      //--- Accurate rather than empty: AgWaitingOn's SYNCING default reads
      //--- "history stability poll not yet run this session", which is false
      //--- after an expiry, because the boot occupancy already ran one.
      g_ag_dynamic_waiting_on = "polls=0/" + (string)AG_HISTORY_STABLE_POLLS;
     }
  }

//+------------------------------------------------------------------+
//| OBSERVABILITY (Phase 2 Stage 6, question SIX FINAL 2026-08-18).  |
//| EVERYTHING BELOW IS LOGGING. It gates nothing, suppresses        |
//| nothing and delays nothing, which is the ruling's own wording    |
//| and is the property the stage's static acceptance row checks by  |
//| grepping that no decision path reads any global declared for it. |
//+------------------------------------------------------------------+

//--- Is the guarded symbol's QUOTE session open right now? This is the
//--- market-closed distinction the four-part proposal called part two, and
//--- it is the difference between a marker that means something and one that
//--- fires every weekend and every nightly break until nobody reads it.
//--- Reads SymbolInfoSessionQuote, never clock arithmetic against a peg this
//--- project has not yet measured. If the symbol reports no quote session at
//--- all the answer is OPEN, never closed: claiming "market closed" without
//--- evidence would explain away a genuinely frozen feed.
bool AgQuoteSessionOpen()
  {
   MqlDateTime dt;
   TimeToStruct(AgServerNow(), dt);
   ENUM_DAY_OF_WEEK dow = (ENUM_DAY_OF_WEEK)dt.day_of_week;
   int now_sec = dt.hour * 3600 + dt.min * 60 + dt.sec;
   datetime from = 0, to = 0;
   bool any_session = false;
   for(int i = 0; i < 8; i++)
     {
      if(!SymbolInfoSessionQuote(_Symbol, dow, i, from, to))
         break;
      any_session = true;
      if(now_sec >= (int)from && now_sec < (int)to)
         return true;
     }
   return !any_session;
  }

//--- The note appended to the LIFE line's waiting_on field. Empty when there
//--- is nothing to say, which is the normal case.
string AgObservabilityNote()
  {
   if(!g_ag_obs_connected)
      return "DEGRADED: disconnected";
   if(g_ag_last_tick_local == 0)
      return "";
   int age = (int)(TimeLocal() - g_ag_last_tick_local);
   if(age < AG_QUOTE_FROZEN_SECONDS)
      return "";
   //--- Frozen while the session is OPEN is the condition worth naming. The
   //--- same freeze while the session is closed is expected and correct, and
   //--- gets a distinct non-DEGRADED note so the artifact still records it
   //--- without claiming a fault.
   return AgQuoteSessionOpen() ? ("quote_age=" + (string)age + "s") : "market closed";
  }

//+------------------------------------------------------------------+
//| ACTIVE-state evaluation (A6, 4.4), run in this exact order:      |
//| Q10 connection check, Q10 reconnect-coherence RESYNC gate (2026- |
//| 08-09 ruling), Q8 anchor sanity, the computation itself,         |
//| Q9 coherence deferral, then the Q2 interim breach posture.       |
//| Sets g_ag_dynamic_waiting_on for the NEXT proof-of-life line     |
//| (AgProofOfLife runs before this dispatch each tick, so every     |
//| field here lags the pass that computed it by one tick, same as   |
//| the rest of the proof-of-life contract).                        |
//+------------------------------------------------------------------+
void AgEvaluateActive()
  {
   //--- Q10: DEGRADED, no breach decisions from a frozen quote -----------
   if(!(bool)TerminalInfoInteger(TERMINAL_CONNECTED))
     {
      g_ag_degraded          = true;
      g_ag_resyncing         = true;   // Q10 NEW RULING 2026-08-09: reconnect must resync
      //--- the RESYNC gate counts fresh polls from the reconnect, the same
      //--- reset the lock expiry path makes before it enters SYNCING
      g_ag_stable_polls       = 0;
      g_ag_last_history_total = -1;
      g_ag_dynamic_waiting_on = "DEGRADED: disconnected, no breach decisions";
      return;
     }
   //--- g_ag_degraded is cleared further below, only once this pass's
   //--- computation actually succeeds (owner finding 2026-08-09): clearing
   //--- it here, on entry, let a HistorySelect failure on the reconnect
   //--- pass show a non-degraded banner over stale numbers.

   //--- Q10 NEW RULING 2026-08-09, reconnect coherence: the first connected
   //--- pass after a disconnect is exactly the condition the SYNCING
   //--- stability counter exists for, so it is reused rather than resuming
   //--- evaluation on the very next tick. No state transition (stays
   //--- ACTIVE); the LIFE line shows the live poll count, prefixed RESYNC
   //--- to read distinctly from initial SYNCING. Numbers stay DEGRADED and
   //--- last-known throughout, since g_ag_degraded has not cleared yet.
   if(g_ag_resyncing)
     {
      if(!AgHistoryStable(AG_HISTORY_STABLE_POLLS))
        {
         g_ag_dynamic_waiting_on = "RESYNC: polls=" + (string)g_ag_stable_polls
                                    + "/" + (string)AG_HISTORY_STABLE_POLLS;
         return;
        }
      g_ag_resyncing = false;
     }

   //--- Q8 (AMENDED 2026-08-09, alert-and-advance): anchor high-water-mark
   //--- sanity check. The pass is NEVER halted. An anomalous forward jump is
   //--- announced loudly and then accepted, so evaluation continues and the
   //--- condition clears itself on this same pass. The original halt could
   //--- not self-clear against a forward-only clock and stalled evaluation
   //--- permanently at every weekend reopen, which is fail-open.
   datetime fresh_anchor   = AgDayAnchor(AgServerNow());
   datetime window_anchor  = AgAnchorSanityCheck(fresh_anchor);
   g_ag_dynamic_waiting_on = g_ag_anchor_jump_note;
   if(g_ag_anchor_jump_note != "")
     {
      //--- journal line every occurrence, popup capped: the same split the
      //--- Q2 interim breach posture already uses below.
      AgInfo(g_ag_anchor_jump_note);
      datetime now_local_anchor = TimeLocal();
      if(g_ag_last_anchor_alert == 0
         || now_local_anchor - g_ag_last_anchor_alert >= AG_LIFE_INTERVAL_SECONDS)
        {
         AgAlertEvent(g_ag_anchor_jump_note
                      + " (jump exceeds one day; evaluation continues, Q8 amendment 2026-08-09)");
         g_ag_last_anchor_alert = now_local_anchor;
        }
     }

   //--- day-rollover journal line, monotonic latch (2.1): fires only when
   //--- the anchor actually advances, never on a backward step. Seeded on
   //--- the first ACTIVE pass WITHOUT logging, so a session start no longer
   //--- reports a rollover that never happened with a jump measured from
   //--- the epoch (owner finding 2026-08-09).
   if(!g_ag_rollover_seeded)
     {
      g_ag_rollover_seeded    = true;
      g_ag_last_logged_anchor = window_anchor;
     }
   else if(window_anchor > g_ag_last_logged_anchor)
     {
      AgInfo("day rollover|old_anchor=" + TimeToString(g_ag_last_logged_anchor, TIME_DATE | TIME_SECONDS)
             + "|new_anchor=" + TimeToString(window_anchor, TIME_DATE | TIME_SECONDS)
             + "|jump=" + (string)(long)(window_anchor - g_ag_last_logged_anchor) + "s");
      g_ag_last_logged_anchor = window_anchor;
     }

   //--- the computation itself --------------------------------------------
   bool ok = true;
   double realized = AgRealized(window_anchor, ok);
   if(!ok)
      return;   // loud WARN already logged inside AgRealized (F6)
   double base = AgDayBase(window_anchor, ok);
   if(!ok)
      return;   // loud WARN already logged inside AgDayBase/AgDealsSumAll
   double floating = AgFloating();
   double limit     = AgLimitCurrency(base, AgInputPercent(), AgInputCurrency());
   double pnl       = realized + floating;

   g_ag_last_anchor      = window_anchor;
   g_ag_last_realized    = realized;
   g_ag_last_floating    = floating;
   g_ag_last_base        = base;
   g_ag_last_limit       = limit;
   g_ag_last_pnl         = pnl;
   g_ag_have_pnl_numbers = true;
   g_ag_degraded         = false;   // cleared here, not on entry: see the note above

   //--- Q9: coherence-deferral, then the Q2 interim breach posture -------
   //--- PHASE 2 STAGE 5: the ratchet runs here, at the top of the breach
   //--- tail, and returns the limit this pass enforces. Placed here and not
   //--- with the computation above for two reasons: min(limit, floor) is
   //--- ratified as PRE-BREACH ONLY, so its only legitimate consumer is the
   //--- comparison directly below, and the region above the breach tail is
   //--- required to stay byte identical across Phase 2.
   double enforced_limit = AgRatchetUpdate(window_anchor, limit, AG_LIFE_INTERVAL_SECONDS);
   long current_count = HistoryDealsTotal();
   //--- VERSION 1 OF THE REALIZED PEAK TRAILING FLOOR (D1 through D8 FINAL
   //--- 2026-08-24). One added call and one changed comparison, both here in
   //--- the breach tail and for the same two reasons the ratchet sits here:
   //--- the peak is PRE-BREACH ONLY (D8) so its only legitimate consumer is
   //--- the comparison directly below, and the region above this tail is
   //--- required to stay byte identical.
   //--- ORDER: after the HistoryDealsTotal read above, deliberately. The fold
   //--- inside AgPeakUpdate re-selects the same window with the same anchor,
   //--- so the count cannot differ either way, and reading it first keeps the
   //--- Q9 deferral's count provably the one Phase 1 took.
   //--- THE TWO TERMS. ratchet_level is -enforced_limit, the day allowance
   //--- measured from the day anchor, which is what this build enforced
   //--- before today. peak_level is the day's realized high water mark minus
   //--- the POST RATCHET enforced_limit (D7), which is the same allowance
   //--- measured from the day's realized high instead. MathMax is D2:
   //--- stricter always wins, in every scenario and with no exceptions.
   //--- WHAT IS COMPARED AGAINST IT IS UNCHANGED, and that is D1.2: pnl is
   //--- realized plus floating, already full account equity relative to the
   //--- day base by the Q2 identity, so an open position diving below the
   //--- level locks immediately rather than waiting to be closed and NO
   //--- Equity read is introduced anywhere. The asymmetry is the mechanism:
   //--- floating can trigger the lock and can never move the level that
   //--- triggers it, the peak being fed by closed deals alone (D1.1).
   //--- The epsilon is the flat 2026-07-30 epsilon, in the same place and in
   //--- the same direction it has always been, erring toward breach.
   double peak_level    = AgPeakUpdate(window_anchor, enforced_limit, AG_LIFE_INTERVAL_SECONDS);
   double ratchet_level = -enforced_limit;
   double lock_level    = MathMax(ratchet_level, peak_level);

   //--- THE LOCK LEVEL LINE. It is the only artifact that can show WHICH of
   //--- the two mechanisms set the level a breach was judged against, which
   //--- is why it carries both terms and the winner rather than the result
   //--- alone. Built here, once, and emitted from two places below: at the
   //--- LIFE cadence on an ordinary ACTIVE pass, and UNCONDITIONALLY at a
   //--- breach declaration, cadence or no cadence.
   //--- `chosen` is honest about what MathMax actually did rather than about
   //--- what a symmetric max might do. The peak term can never sit BELOW the
   //--- ratchet term, a running maximum starting at zero and peak_level being
   //--- peak minus the same enforced_limit the ratchet term negates, so the
   //--- field reads `tie` while the day has no realized gain and `peak` once
   //--- it has one. `ratchet` is unreachable while that invariant holds and
   //--- is written here so that seeing it in a journal is a finding.
   string chosen = (peak_level > ratchet_level)
                   ? "peak"
                   : ((peak_level < ratchet_level) ? "ratchet" : "tie");
   string lock_level_line = "lock level|enforced_limit=" + DoubleToString(enforced_limit, 2)
                            + "|peak=" + DoubleToString(g_ag_peak_currency, 2)
                            + "|ratchet_level=" + DoubleToString(ratchet_level, 2)
                            + "|peak_level=" + DoubleToString(peak_level, 2)
                            + "|chosen=" + chosen
                            + "|pnl=" + DoubleToString(pnl, 2)
                            + "|realized=" + DoubleToString(realized, 2)
                            + "|floating=" + DoubleToString(floating, 2);
   datetime now_local_level = TimeLocal();   // A1 clock class, as every cadence here is
   bool level_line_due = (g_ag_last_locklevel_log == 0
                          || now_local_level - g_ag_last_locklevel_log >= AG_LIFE_INTERVAL_SECONDS);

   bool breach_now = (pnl <= lock_level + AG_PNL_EPSILON);
   if(breach_now)
     {
      if(current_count == g_ag_last_deal_count && !g_ag_breach_deferred_once)
        {
         AgWarn("breach deferred one pass: no new deal visible, count=" + (string)current_count);
         g_ag_breach_deferred_once = true;
        }
      else
        {
         //--- PHASE 2 STAGE 3 replaces the Q2 interim posture here. Phase 1
         //--- shouted and stayed ACTIVE because it had no lock to take; this
         //--- build takes the lock. The Q9 deferral above is untouched and
         //--- still bounds the delay at exactly one pass.
         //--- The breach time is TimeCurrent, per Q7 (FINAL): it feeds
         //--- AgNextDayAnchor and no other clock may reach an anchor
         //--- decision. It is read once here so every bound below and the
         //--- persisted breach_time all refer to the same instant.
         g_ag_breach_deferred_once = false;
         g_ag_last_deal_count      = current_count;
         //--- The snapshot is the ENFORCED limit, not the raw live one. The
         //--- floor is what ACTIVE enforced up to this instant, so Q6's
         //--- snapshot is automatically the floor at the moment of breach and
         //--- needs no extra obligation; snapshotting the live value instead
         //--- would silently loosen the locked window by exactly the amount
         //--- the ratchet had been holding back.
         //--- Emitted BEFORE the declaration and unconditionally, so the
         //--- journal carries the level this breach was judged against on
         //--- the same pass that acted on it, ahead of the breach
         //--- arithmetic and the transition lines. A declaration returns
         //--- below, so the cadence copy at the end of this function is
         //--- never reached on this path and the line cannot double.
         AgInfo(lock_level_line);
         g_ag_last_locklevel_log = now_local_level;
         AgDeclareLock(AgServerNow(), enforced_limit, base, pnl, realized, floating);
         return;   // LOCKED from this pass on; nothing further is ACTIVE work
        }
     }
   else
      g_ag_breach_deferred_once = false;
   g_ag_last_deal_count = current_count;

   //--- The LIFE-cadence copy. Reached on every ACTIVE pass that did not
   //--- declare, the deferred-breach pass included, which is deliberate: the
   //--- one pass Q9 holds a breach back for is exactly the pass a reader
   //--- most wants the level from.
   if(level_line_due)
     {
      AgInfo(lock_level_line);
      g_ag_last_locklevel_log = now_local_level;
     }
  }

//+------------------------------------------------------------------+
//| Visible refusal (Q4, ruling 2026-08-03). Sets the refusal        |
//| flag and draws the dated REFUSED banner before every refusal     |
//| return in OnInit, both paths. OnDeinit skips the banner clear    |
//| while the flag is set, so the refusal stays on the chart as a    |
//| dated event record, not an apparent live state, until the next   |
//| attach on that chart or the terminal restart.                    |
//+------------------------------------------------------------------+
int AgRefuseInit(const int retcode, const string reason)
  {
   g_init_refused = true;
   AgBanner("REFUSED " + TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS)
            + " (local " + TimeToString(TimeLocal(), TIME_DATE | TIME_SECONDS) + ")",
            reason, 0, "n/a (init refused)");
   return retcode;
  }

//+------------------------------------------------------------------+
//| Enter SAFE_HALT. Not a lock: closes nothing, sweeps nothing,     |
//| excluded from expiry, manual restart only (charter, A1).         |
//+------------------------------------------------------------------+
void AgEnterSafeHalt(const string reason)
  {
   AgHaltSetFlag(reason);
   if(!AgHaltSave())
      AgAlertEvent("SAFE_HALT could not be persisted, halt holds in memory only for this session");
   GlobalVariableSet(AgGvHaltFlag(), 1.0);
   GlobalVariablesFlush();
   AgTransition(AG_STATE_SAFE_HALT, reason, "closes=nothing|resume=manual delete of " + AgHaltPath());
   AgAlertEvent("SAFE_HALT: " + reason + ". Guardian is NOT protecting the account. "
                + "Delete " + AgHaltPath() + " while the EA is stopped, then restart.");
   AgRefreshBanner();
  }

//+------------------------------------------------------------------+
//| TELEGRAM ALERTS, TG-1 (B), design addendum items 1, 2 and 8.     |
//| The EA writes the alert queue and makes no network call. Nothing |
//| here is called from AgEvaluateActive, AgBootDerivation,          |
//| AgEvaluateLocked, AgDeclareLock, AgEnterLockFromBoot or          |
//| AgTransition, and nothing here is read by a decision path: the   |
//| producer reads, at the end of the tick, the globals those        |
//| functions leave, and the two pure readers AgFloorEffectiveLimit  |
//| and AgPeakEffectiveLevel reproduce what the pass enforced.       |
//+------------------------------------------------------------------+

//--- the common result line of every event, as the state reads now (1.2)
void AgTgPnlNow(int &mode, double &pnl, double &limit)
  {
   //--- the breach snapshot while a loss lock holds; a Manual Lockout alone
   //--- has no day result to show and reads not computed yet (R3)
   if(g_ag_state == AG_STATE_LOCKED && g_ag_lock_reason != AG_LOCK_NONE && g_ag_state_limit_snap > 0.0)
     {
      mode  = AG_TG_PNL_LOCKED;
      pnl   = AccountInfoDouble(ACCOUNT_BALANCE) + AgFloating() - g_ag_state_base_snap;
      limit = g_ag_state_limit_snap;
      return;
     }
   if(g_ag_state == AG_STATE_ACTIVE && g_ag_have_pnl_numbers)
     {
      mode  = AG_TG_PNL_ACTIVE;
      pnl   = g_ag_last_pnl;
      limit = AgFloorEffectiveLimit(g_ag_last_limit, g_ag_last_anchor);
      return;
     }
   //--- SYNCING, SAFE_HALT, ACTIVE before its first pass, and a CORRUPT_STATE
   //--- lock, whose zeroed snapshot gives no day result to show
   mode  = AG_TG_PNL_NONE;
   pnl   = 0.0;
   limit = 0.0;
  }

//--- numbered and appended; the bound applies at once (1.12)
void AgTgAppend(AgTgEvent &e)
  {
   e.seq = g_ag_tgq_next_seq;
   g_ag_tgq_next_seq++;
   ArrayResize(g_ag_tgq_events, g_ag_tgq_count + 1);
   g_ag_tgq_events[g_ag_tgq_count] = e;
   g_ag_tgq_count++;
   int forgotten = AgTgQueueTrim(g_ag_tgq_events, g_ag_tgq_count, AG_TGQ_MAX_EVENTS);
   if(forgotten > 0)
      AgWarn(AgTgQueueOverflowLine(forgotten));
   g_ag_tgq_dirty = true;
  }

//--- one event, with its common line given; held until the load when the
//--- queue is not loaded yet (1.4)
void AgTgPushFull(const int code, const int pnl_mode, const double pnl, const double limit,
                  const double x1 = 0, const double x2 = 0, const double x3 = 0, const double x4 = 0,
                  const double x5 = 0, const double x6 = 0, const double x7 = 0, const double x8 = 0)
  {
   AgTgEvent e;
   e.seq      = 0;
   e.code     = code;
   e.server_t = (long)TimeCurrent();
   e.local_t  = (long)TimeLocal();
   e.state    = (int)g_ag_state;
   e.pnl_mode = pnl_mode;
   e.balance  = AccountInfoDouble(ACCOUNT_BALANCE);
   e.equity   = e.balance + AgFloating();
   e.pnl      = pnl;
   e.limit    = limit;
   e.x[0] = x1; e.x[1] = x2; e.x[2] = x3; e.x[3] = x4;
   e.x[4] = x5; e.x[5] = x6; e.x[6] = x7; e.x[7] = x8;
   if(!g_ag_tgq_loaded)
     {
      ArrayResize(g_ag_tgq_held, g_ag_tgq_held_count + 1);
      g_ag_tgq_held[g_ag_tgq_held_count] = e;
      g_ag_tgq_held_count++;
      return;
     }
   AgTgAppend(e);
  }

//--- one event, with the common line as the state reads now
void AgTgPush(const int code, const double x1 = 0, const double x2 = 0, const double x3 = 0,
              const double x4 = 0, const double x5 = 0, const double x6 = 0,
              const double x7 = 0, const double x8 = 0)
  {
   int    mode  = AG_TG_PNL_NONE;
   double pnl   = 0.0;
   double limit = 0.0;
   AgTgPnlNow(mode, pnl, limit);
   AgTgPushFull(code, mode, pnl, limit, x1, x2, x3, x4, x5, x6, x7, x8);
  }

//--- the snapshot line's figures, all globals the code already keeps (item 2)
void AgTgSnapshotNow(AgTgSnapshot &s)
  {
   double balance  = AccountInfoDouble(ACCOUNT_BALANCE);
   double floating = AgFloating();
   int    mode     = AG_TG_PNL_NONE;
   double pnl      = 0.0;
   double limit    = 0.0;
   AgTgPnlNow(mode, pnl, limit);
   double enforced = AgFloorEffectiveLimit(g_ag_last_limit, g_ag_last_anchor);
   s.local_t          = (long)TimeLocal();
   s.server_t         = (long)TimeCurrent();
   s.state            = (int)g_ag_state;
   s.reason           = (int)g_ag_lock_reason;
   s.seconds_in_state = AgSecondsInState();
   s.connected        = g_ag_obs_connected ? 1 : 0;
   s.block            = g_ag_tp_block_code;
   s.pnl_mode         = mode;
   s.balance          = balance;
   s.floating         = floating;
   s.equity           = balance + floating;
   s.pnl              = pnl;
   s.limit            = limit;
   s.live_limit       = g_ag_last_limit;
   s.enforced_limit   = enforced;
   s.peak             = g_ag_peak_currency;
   s.peak_level       = AgPeakEffectiveLevel(enforced, g_ag_last_anchor);
   s.anchor           = (long)g_ag_last_anchor;
   s.locked_until     = (long)AgManualEffectiveEnd(g_ag_locked_until, g_ag_ml_active, g_ag_ml_end);   // ML-16
   s.limit_snap       = g_ag_state_limit_snap;
   s.base_snap        = g_ag_state_base_snap;
   s.percent          = AgInputPercent();
   s.currency         = AgInputCurrency();
   s.sweep_open       = AgSweepOpenCount();
   s.sweep_held       = AgSweepHeldCount();
  }

//--- the write, quiet: a failure is a deferral journaled at the LIFE cadence
//--- and retried on the next tick, never a popup (1.3). At most once per tick,
//--- and only when something changed or the snapshot is 30 s old.
void AgTgQueueWrite(const bool force)
  {
   if(!g_ag_tgq_loaded || !g_owns_mutex)
      return;
   datetime now_local = TimeLocal();
   if(!force && !g_ag_tgq_dirty && g_ag_tgq_last_write != 0
      && now_local - g_ag_tgq_last_write < AG_LIFE_INTERVAL_SECONDS)
      return;
   AgTgSnapshot s;
   AgTgSnapshotNow(s);
   string text = AgTgQueueSerialize(g_ag_login, g_ag_tgq_next_seq, g_ag_tgq_latch_anchor,
                                    g_ag_tgq_s9_mask, AgTgSnapshotLine(s, AG_BUILD_LABEL),
                                    g_ag_tgq_events, g_ag_tgq_count);
   if(AgAtomicWrite(AgTgQueuePath(g_ag_login), text, true))
     {
      g_ag_tgq_dirty      = false;
      g_ag_tgq_last_write = now_local;
      g_ag_tgq_deferred   = 0;
      //--- ML-37: the file now holds every event of the model, so the last S3
      //--- among them has reached it; a write that carries none keeps the record
      g_ag_tgp_s3_announced = AgTgS3HaltTimeIn(g_ag_tgq_events, g_ag_tgq_count, g_ag_tgp_s3_announced);
      return;
     }
   g_ag_tgq_deferred++;
   if(g_ag_tgq_last_deferred == 0 || now_local - g_ag_tgq_last_deferred >= AG_LIFE_INTERVAL_SECONDS)
     {
      AgInfo(AgTgQueueDeferredLine(g_ag_tgq_deferred));
      g_ag_tgq_last_deferred = now_local;
     }
  }

//--- the events pushed before the load, numbered after the loaded ones
void AgTgAppendHeld()
  {
   for(int i = 0; i < g_ag_tgq_held_count; i++)
      AgTgAppend(g_ag_tgq_held[i]);
   g_ag_tgq_held_count = 0;
   ArrayResize(g_ag_tgq_held, 0);
  }

//--- the load, right after the mutex is acquired (1.4). A file that does not
//--- parse is quarantined under a free name, never deleted (1.5); numbering
//--- goes on from the larger of E.next_seq and the acknowledgement plus one.
void AgTgQueueLoad()
  {
   string path    = AgTgQueuePath(g_ag_login);
   double ack     = 0.0;
   GlobalVariableGet(AgGvTgAck(g_ag_login), ack);
   long   ack_seq = (long)ack;
   if(!FileIsExist(path))
     {
      g_ag_tgq_count        = 0;
      ArrayResize(g_ag_tgq_events, 0);
      g_ag_tgq_next_seq     = ack_seq + 1;
      g_ag_tgq_latch_anchor = 0;
      g_ag_tgq_s9_mask      = 0;
      g_ag_tgq_loaded       = true;
      g_ag_tgq_dirty        = true;
      AgInfo(AgTgQueueLoadedLine(0, g_ag_tgq_next_seq));
      AgTgAppendHeld();
      return;
     }
   string text = "";
   if(!AgTgQueueReadText(path, text))
     {
      datetime now_local = TimeLocal();
      if(g_ag_tgq_last_load_warn == 0 || now_local - g_ag_tgq_last_load_warn >= AG_LIFE_INTERVAL_SECONDS)
        {
         AgWarn("alerts queue exists but cannot be opened, error " + (string)GetLastError()
                + "; nothing is written until a load succeeds, retried every tick");
         g_ag_tgq_last_load_warn = now_local;
        }
      return;
     }
   long         login        = 0;
   long         next_seq     = 0;
   long         latch_anchor = 0;
   int          s9_mask      = 0;
   AgTgSnapshot snap;
   string       build        = "";
   AgTgEvent    loaded[];
   int          count        = 0;
   string       why          = "";
   bool ok = AgTgQueueParse(text, login, next_seq, latch_anchor, s9_mask, snap, build, loaded, count, why);
   if(ok && login != g_ag_login)
     {
      ok  = false;
      why = "carries login " + (string)login;
     }
   if(!ok)
     {
      string bad = AgStateQuarantinePath(path);
      if(!FileMove(path, 0, bad, FILE_REWRITE))
         AgWarn("alerts queue quarantine move FAILED onto " + bad + ", error " + (string)GetLastError());
      AgWarn(AgTgQueueQuarantinedLine(bad, why));
      g_ag_tg_init_quarantine |= 16;
      g_ag_tgq_count        = 0;
      ArrayResize(g_ag_tgq_events, 0);
      g_ag_tgq_next_seq     = ack_seq + 1;
      g_ag_tgq_latch_anchor = 0;
      g_ag_tgq_s9_mask      = 0;
      g_ag_tgq_loaded       = true;
      g_ag_tgq_dirty        = true;
      AgTgAppendHeld();
      return;
     }
   ArrayResize(g_ag_tgq_events, count);
   for(int i = 0; i < count; i++)
      g_ag_tgq_events[i] = loaded[i];
   g_ag_tgq_count        = count;
   AgTgQueueForget(g_ag_tgq_events, g_ag_tgq_count, ack_seq);
   g_ag_tgq_next_seq     = AgTgNextSeqAfterLoad(next_seq, ack_seq);
   g_ag_tgq_latch_anchor = latch_anchor;
   g_ag_tgq_s9_mask      = s9_mask;
   g_ag_tgq_loaded       = true;
   g_ag_tgq_dirty        = true;
   AgInfo(AgTgQueueLoadedLine(g_ag_tgq_count, g_ag_tgq_next_seq));
   AgTgAppendHeld();
  }

//--- forget what the service has acknowledged, one GV read per tick (1.6)
void AgTgAckRead()
  {
   double ack = 0.0;
   if(!GlobalVariableGet(AgGvTgAck(g_ag_login), ack))
      return;
   if(AgTgQueueForget(g_ag_tgq_events, g_ag_tgq_count, (long)ack) > 0)
      g_ag_tgq_dirty = true;
  }

//--- a refused start never touches the queue; one GV write instead (1.10)
void AgTgSetRefused(const int code)
  {
   GlobalVariableSet(AgGvTgRefused(g_ag_login), (double)((long)TimeLocal() * 100 + code));
   GlobalVariablesFlush();
  }

//--- which lock, halt, floor, peak or lockout file a loud write failure named (S17)
int AgTgFileKind(const string path)
  {
   if(path == AgStatePath()) return 1;
   if(path == AgHaltPath())  return 2;
   if(path == AgFloorPath()) return 3;
   if(path == AgPeakPath())  return 4;
   if(path == AgManualPath()) return 6;
   return 0;
  }

//+------------------------------------------------------------------+
//| S12 IN EVERY STATE (addendum item 8, rulings of 2026-10-20 and   |
//| 2026-10-21). Sweep.mqh's four account wide reads, once per tick, |
//| named as the sweep names them. Outside LOCKED it opens a local   |
//| episode: the journal line at entry and every                     |
//| AG_SWEEP_CADENCE_PASSES ticks, the restored line at exit, and in |
//| ACTIVE one Alert at entry and one at exit and the banner's       |
//| CANNOT_TRADE sub-condition. SYNCING and SAFE_HALT journal only.  |
//| A block that still holds when the guardian enters ACTIVE opens   |
//| an ACTIVE episode, with its Alert. Leaving ACTIVE while blocked  |
//| ends the episode with no exit Alert; in LOCKED the sweep keeps   |
//| its own lines and popups, unchanged. ALERTING ONLY: no state,    |
//| transition, breach test, sweep branch or expiry reads the result.|
//+------------------------------------------------------------------+
void AgTgPermissionRead()
  {
   string name = "";
   AgTradeAllowed(name);
   g_ag_tp_block_name = name;
   g_ag_tp_block_code = AgTgBlockCode(name);
   g_ag_tp_blocked    = (g_ag_tp_block_code != 0);

   int  st   = (int)g_ag_state;
   bool want = g_ag_tp_blocked && st != AG_STATE_LOCKED;
   if(g_ag_tp_episode && (!want || st != g_ag_tp_episode_state || name != g_ag_tp_episode_name))
     {
      if(!g_ag_tp_blocked)
        {
         AgInfo(AgTgTradeRestoredLine(g_ag_tp_episode_name,
                                      AgStateName((ENUM_AG_STATE)g_ag_tp_episode_state)));
         if(g_ag_tp_episode_state == AG_STATE_ACTIVE && st == AG_STATE_ACTIVE)
            AgAlertEvent("trading restored while ACTIVE: " + g_ag_tp_episode_name + " cleared");
        }
      g_ag_tp_episode = false;
     }
   if(want && !g_ag_tp_episode)
     {
      g_ag_tp_episode       = true;
      g_ag_tp_episode_state = st;
      g_ag_tp_episode_name  = name;
      g_ag_tp_episode_ticks = 0;
      AgInfo(AgTgTradeBlockedLine(name, AgStateName((ENUM_AG_STATE)st)));
      if(st == AG_STATE_ACTIVE)
         AgAlertEvent("CANNOT_TRADE while ACTIVE: " + name
                      + "; a breach would still lock the account, and the guardian could not"
                      + " close positions until trading is restored");
     }
   else if(want)
     {
      g_ag_tp_episode_ticks++;
      if(g_ag_tp_episode_ticks % AG_SWEEP_CADENCE_PASSES == 0)
         AgInfo(AgTgTradeBlockedLine(name, AgStateName((ENUM_AG_STATE)st)));
     }
  }

//--- the LIFE line's note while a block holds outside LOCKED
string AgTgPermissionNote()
  {
   if(!g_ag_tp_blocked || g_ag_state == AG_STATE_LOCKED)
      return "";
   return "CANNOT_TRADE: " + g_ag_tp_block_name;
  }

//--- the sweep's four events, noted at their own sites in Sweep.mqh
void AgTgDrainSweepNotes()
  {
   int n = ArraySize(g_ag_sweep_notes);
   for(int i = 0; i < n; i++)
     {
      AgSweepNote note = g_ag_sweep_notes[i];
      if(note.kind == AG_SWEEP_NOTE_COMPLETE)
         AgTgPush(AG_TG_S6C, note.a, note.b, note.c, note.d, note.e);
      else if(note.kind == AG_SWEEP_NOTE_HOLD)
         AgTgPush(AG_TG_S6H, (double)note.ticket, note.is_order, note.a, (double)(long)note.next_open);
      else if(note.kind == AG_SWEEP_NOTE_FLATTENED)
         AgTgPush(AG_TG_S6F, (double)note.ticket, note.is_order);
      else if(note.kind == AG_SWEEP_NOTE_ACCEL_DONE)
         AgTgPush(AG_TG_S7, (double)note.ticket, note.a);
     }
   ArrayResize(g_ag_sweep_notes, 0);
  }

//+------------------------------------------------------------------+
//| THE ALERT PRODUCER (addendum 1.11), at the end of OnTimer and    |
//| just before the SAFE_HALT return. It compares this tick's        |
//| globals with the ones it kept from the last tick and pushes      |
//| events on the edges, then forgets what the service acknowledged  |
//| and writes the queue. A completed ACTIVE pass is one the         |
//| dispatch ran in ACTIVE with no DEGRADED or RESYNC return and no   |
//| history read failure, read from the markers OnTimer sets just    |
//| before the dispatch.                                             |
//+------------------------------------------------------------------+
void AgTgProduce()
  {
   if(!g_owns_mutex)
      return;
   if(!g_ag_tgq_loaded)
      AgTgQueueLoad();   // a load OnInit could not take is retried every tick

   int      st        = (int)g_ag_state;
   int      prev      = g_ag_tgp_prev_state;
   datetime now_local = TimeLocal();
   bool pass_completed = (g_ag_tgp_dispatch_state == AG_STATE_ACTIVE)
                         && !g_ag_degraded && !g_ag_resyncing
                         && g_ag_history_fail_count == g_ag_tgp_dispatch_fails;
   //--- Manual Lockout (ML-17 (A)): LOCKED by the lockout alone, no loss lock reason
   bool ml_only = (st == AG_STATE_LOCKED && g_ag_lock_reason == AG_LOCK_NONE && g_ag_ml_active);

   //--- S3, SAFE_HALT: once per init, on its first tick. After a chart
   //--- timeframe or symbol change none for the same SAFE_HALT an earlier S3
   //--- already announced; a SAFE_HALT new at this init always sends it
   //--- (ML-35 (1), ML-37)
   if(st == AG_STATE_SAFE_HALT && !g_ag_tgp_s3_sent)
     {
      g_ag_tgp_s3_sent = true;
      if(!AgTgS3Silenced(g_ag_tgp_quiet_start, g_ag_tgp_s3_announced, g_ag_halt_time))
         AgTgPush(AG_TG_S3, g_ag_tg_halt_kind, (double)(long)g_ag_halt_time, g_ag_tg_halt_chain,
                  AG_CRASH_LOOP_WINDOW_SECONDS);
      g_ag_tgp_quiet_start = false;
     }

   //--- the SYNCING exits: the first after this init is S1 or S16, none into
   //--- a Manual Lockout alone (ML-30, ML-34) and none after a chart timeframe
   //--- or symbol change (ML-35 (1)); an exit after an expiry is S8, or S25
   //--- after a lockout's own end (ML-17 (A))
   if(prev == AG_STATE_SYNCING && st == AG_STATE_ACTIVE && !g_ag_tgp_first_exit_done)
     {
      g_ag_tgp_first_exit_done = true;
      g_ag_tgp_s1_pending      = !g_ag_tgp_quiet_start;   // the figures come with the first completed pass
      g_ag_tgp_quiet_start     = false;
     }
   if(prev == AG_STATE_SYNCING && st == AG_STATE_LOCKED)
     {
      if(g_ag_tgp_first_exit_done && g_ag_tgp_s25_pending)
        {
         g_ag_tgp_s25_pending = false;
         AgTgPush(AG_TG_S25, 2, (double)(long)g_ag_tgp_s25_end, (double)(long)g_ag_locked_until,
                  (int)g_ag_lock_reason);
        }
      else if(g_ag_tgp_first_exit_done && g_ag_tgp_s8_pending)
        {
         g_ag_tgp_s8_pending = false;
         AgTgPush(AG_TG_S8, 2, (double)(long)g_ag_locked_until, g_ag_state_limit_snap);
        }
      else
        {
         g_ag_tgp_first_exit_done = true;
         if(!ml_only && !g_ag_tgp_quiet_start)
           {
            int mask = (g_ag_tg_init_source_mask != 0) ? g_ag_tg_init_source_mask : 4;
            AgTgPush(AG_TG_S16, (int)g_ag_lock_reason, (double)(long)g_ag_locked_until, mask,
                     g_ag_state_limit_snap, PositionsTotal(), AgSweepCountPendings());
           }
         g_ag_tgp_quiet_start = false;
        }
     }
   if(prev == AG_STATE_LOCKED && st == AG_STATE_SYNCING)
     {
      //--- one release, one outcome pending: the other flag is cleared, so an
      //--- outcome an earlier release left unsent never doubles or replaces this one
      g_ag_tgp_s25_pending = g_ag_tgp_prev_ml_only;
      g_ag_tgp_s8_pending  = !g_ag_tgp_prev_ml_only;
      if(g_ag_tgp_prev_ml_only)
         g_ag_tgp_s25_end = g_ag_tgp_prev_ml_end;
      else
         g_ag_tgp_s8_expired_until = g_ag_tgp_prev_locked_until;
     }

   //--- the completed ACTIVE pass: S1, S8 released, S25 released, S9, S19 held raise, S20
   if(pass_completed)
     {
      double enforced   = AgFloorEffectiveLimit(g_ag_last_limit, g_ag_last_anchor);
      double peak_level = AgPeakEffectiveLevel(enforced, g_ag_last_anchor);
      if(g_ag_tgp_s1_pending)
        {
         g_ag_tgp_s1_pending = false;
         AgTgPushFull(AG_TG_S1, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                      AgInputPercent(), AgInputCurrency(), g_ag_last_limit, enforced);
        }
      if(g_ag_tgp_s8_pending && st == AG_STATE_ACTIVE)
        {
         g_ag_tgp_s8_pending = false;
         AgTgPushFull(AG_TG_S8, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                      1, (double)(long)g_ag_tgp_s8_expired_until, enforced);
        }
      if(g_ag_tgp_s25_pending && st == AG_STATE_ACTIVE)
        {
         g_ag_tgp_s25_pending = false;
         AgTgPushFull(AG_TG_S25, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                      1, (double)(long)g_ag_tgp_s25_end);
        }
      if(st == AG_STATE_ACTIVE)
        {
         //--- S9 (TG-3 (B)). The latch lives in the queue file's E line, so a
         //--- restart neither repeats a level nor loses one.
         if(g_ag_tgq_latch_anchor != (long)g_ag_last_anchor)
           {
            g_ag_tgq_latch_anchor = (long)g_ag_last_anchor;
            g_ag_tgq_s9_mask      = 0;
            g_ag_tgq_dirty        = true;
           }
         double share       = AgTgShareUsed(peak_level, enforced, g_ag_last_pnl);
         int    mask_before = g_ag_tgq_s9_mask;
         int    level       = AgTgS9Step(share, g_ag_tgq_s9_mask);
         if(g_ag_tgq_s9_mask != mask_before)
            g_ag_tgq_dirty = true;
         if(level > 0)
            AgTgPushFull(AG_TG_S9, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                         level, share, enforced, g_ag_last_pnl - peak_level);
         //--- S19, a raised limit the ratchet holds, once per day
         if(g_ag_last_limit > enforced + AG_PNL_EPSILON && g_ag_tgp_s19_day_anchor != g_ag_last_anchor)
           {
            g_ag_tgp_s19_day_anchor = g_ag_last_anchor;
            AgTgPushFull(AG_TG_S19, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                         2, g_ag_last_limit, enforced);
           }
        }
      //--- S20, the day anchor advanced by more than one day
      if(g_ag_tgp_anchor_seeded && (long)g_ag_last_anchor - (long)g_ag_tgp_prev_anchor > 86400)
         AgTgPushFull(AG_TG_S20, AG_TG_PNL_ACTIVE, g_ag_last_pnl, enforced,
                      (double)(long)g_ag_tgp_prev_anchor, (double)(long)g_ag_last_anchor,
                      (double)((long)g_ag_last_anchor - (long)g_ag_tgp_prev_anchor));
      g_ag_tgp_prev_anchor   = g_ag_last_anchor;
      g_ag_tgp_anchor_seeded = true;
     }

   //--- S4, ACTIVE to LOCKED, with the breach pass's figures. The crossed
   //--- limit by the plan's field map: the peak when the peak set the level,
   //--- else the held floor when it was below the live limit, else the smaller
   //--- of the two legs. A Manual Lockout alone is S5 instead, with the
   //--- engaging pass's figures, sent at the engagement only (ML-17 (A), ML-30).
   if(prev == AG_STATE_ACTIVE && st == AG_STATE_LOCKED && ml_only)
     {
      double ml_enforced = AgFloorEffectiveLimit(g_ag_last_limit, g_ag_last_anchor);
      AgTgPushFull(AG_TG_S5, g_ag_have_pnl_numbers ? AG_TG_PNL_ACTIVE : AG_TG_PNL_NONE,
                   g_ag_have_pnl_numbers ? g_ag_last_pnl : 0.0, g_ag_have_pnl_numbers ? ml_enforced : 0.0,
                   (double)(long)g_ag_ml_end, (double)(long)AgNextDayAnchor(g_ag_ml_engaged),
                   (double)((long)g_ag_ml_end - (long)g_ag_ml_engaged), PositionsTotal(), AgSweepCountPendings());
     }
   else if(prev == AG_STATE_ACTIVE && st == AG_STATE_LOCKED)
     {
      double snap = g_ag_state_limit_snap;
      int    kind = 2;
      if(AgPeakEffectiveLevel(snap, g_ag_last_anchor) > -snap)
         kind = 4;
      else if(snap < g_ag_last_limit - AG_PNL_EPSILON)
         kind = 3;
      else if(g_ag_last_base * AgInputPercent() / 100.0 <= AgInputCurrency())
         kind = 1;
      AgTgPushFull(AG_TG_S4, AG_TG_PNL_ACTIVE, g_ag_last_pnl, snap,
                   kind, (double)(long)g_ag_locked_until, snap, AgInputPercent(), AgInputCurrency(),
                   g_ag_peak_currency, PositionsTotal(), AgSweepCountPendings());
     }
   //--- ML-17 (A): a lockout that ended while a loss lock holds the account;
   //--- an extension sends nothing (ML-30)
   if(prev == AG_STATE_LOCKED && st == AG_STATE_LOCKED && !g_ag_ml_active && g_ag_tgp_prev_ml_active)
      AgTgPush(AG_TG_S25, 2, (double)(long)g_ag_tgp_prev_ml_end, (double)(long)g_ag_locked_until,
               (int)g_ag_lock_reason);

   //--- S10, the broker connection back after 30 s or more
   if(g_ag_tgp_prev_connected && !g_ag_obs_connected)
     {
      g_ag_tgp_disc_local  = now_local;
      g_ag_tgp_disc_server = TimeCurrent();
     }
   else if(!g_ag_tgp_prev_connected && g_ag_obs_connected && g_ag_tgp_disc_local > 0)
     {
      int gap = (int)(now_local - g_ag_tgp_disc_local);
      if(gap >= 30)
         AgTgPush(AG_TG_S10, (double)(long)g_ag_tgp_disc_server, (double)(long)TimeCurrent(), gap);
      g_ag_tgp_disc_local = 0;
     }
   g_ag_tgp_prev_connected = g_ag_obs_connected;

   //--- S12, each edge of the account wide block, in every state
   if(g_ag_tp_block_code != g_ag_tgp_prev_block_code)
     {
      if(g_ag_tp_block_code != 0)
         AgTgPush(AG_TG_S12, 1, g_ag_tp_block_code, st);
      else
         AgTgPush(AG_TG_S12, 0, g_ag_tgp_prev_block_code, st);
      g_ag_tgp_prev_block_code = g_ag_tp_block_code;
     }

   //--- S17, a loud write failure of a lock, halt, floor or peak file
   if(g_ag_write_fail_count != g_ag_tgp_prev_write_fail)
     {
      g_ag_tgp_prev_write_fail = g_ag_write_fail_count;
      AgTgPush(AG_TG_S17, AgTgFileKind(g_ag_write_fail_path), 1);
     }

   //--- S19 while LOCKED: live inputs that differ from the captured ones,
   //--- the condition AgEvaluateLocked journals, once per lock
   if(prev != AG_STATE_LOCKED && st == AG_STATE_LOCKED)
      g_ag_tgp_s19_lock_sent = false;
   if(st == AG_STATE_LOCKED && !g_ag_tgp_s19_lock_sent && g_ag_lock_inputs_captured
      && (AgInputPercent() != g_ag_locked_in_percent || AgInputCurrency() != g_ag_locked_in_currency))
     {
      g_ag_tgp_s19_lock_sent = true;
      int which = ((AgInputPercent() != g_ag_locked_in_percent) ? 1 : 0)
                + ((AgInputCurrency() != g_ag_locked_in_currency) ? 2 : 0);
      AgTgPush(AG_TG_S19, 1, AgInputPercent(), g_ag_state_limit_snap, AgInputCurrency(), which);
     }

   //--- S21, a history read failure or a derivation not evaluable, at most
   //--- once per 300 s
   if(g_ag_history_fail_count != g_ag_tgp_prev_fail_count)
     {
      g_ag_tgp_prev_fail_count = g_ag_history_fail_count;
      if(g_ag_tgp_last_s21 == 0 || now_local - g_ag_tgp_last_s21 >= 300)
        {
         g_ag_tgp_last_s21 = now_local;
         bool not_evaluable = (g_ag_dynamic_waiting_on == "boot derivation not evaluable, retrying");
         AgTgPush(AG_TG_S21, not_evaluable ? 2 : 1, g_ag_history_fail_count);
        }
     }

   //--- S22, SYNCING for 300 s or more, once per occupancy
   if(st != AG_STATE_SYNCING)
      g_ag_tgp_s22_sent = false;
   else if(!g_ag_tgp_s22_sent && AgSecondsInState() >= 300)
     {
      g_ag_tgp_s22_sent = true;
      AgTgPush(AG_TG_S22, AgSecondsInState(), g_ag_obs_connected ? 2 : 1);
     }

   //--- S24, the mutex overwritten by another instance
   if(g_ag_mutex_overwritten && !g_ag_tgp_s24_sent)
     {
      g_ag_tgp_s24_sent = true;
      AgTgPush(AG_TG_S24);
     }

   AgTgDrainSweepNotes();

   g_ag_tgp_prev_state        = st;
   g_ag_tgp_prev_locked_until = g_ag_locked_until;
   g_ag_tgp_prev_ml_active    = g_ag_ml_active;
   g_ag_tgp_prev_ml_end       = g_ag_ml_end;
   g_ag_tgp_prev_ml_only      = ml_only;

   AgTgAckRead();
   AgTgQueueWrite(false);
  }

//--- at the top of OnInit: an in place re-init inherits every global, so
//--- the alert state starts afresh here and the queue is loaded again
void AgTgInitReset()
  {
   g_ag_tgq_loaded          = false;
   g_ag_tgq_dirty           = false;
   g_ag_tgq_count           = 0;
   ArrayResize(g_ag_tgq_events, 0);
   g_ag_tgq_held_count      = 0;
   ArrayResize(g_ag_tgq_held, 0);
   g_ag_tgq_last_write      = 0;
   g_ag_tgq_deferred        = 0;
   g_ag_tgq_last_deferred   = 0;
   g_ag_tgq_last_load_warn  = 0;
   ArrayResize(g_ag_sweep_notes, 0);
   g_ag_tp_blocked          = false;
   g_ag_tp_block_name       = "";
   g_ag_tp_block_code       = 0;
   g_ag_tp_episode          = false;
   g_ag_tp_episode_state    = 0;
   g_ag_tp_episode_name     = "";
   g_ag_tp_episode_ticks    = 0;
   g_ag_tgp_prev_state      = 0;
   g_ag_tgp_prev_locked_until = 0;
   g_ag_tgp_first_exit_done = false;
   g_ag_tgp_s1_pending      = false;
   g_ag_tgp_s8_pending      = false;
   g_ag_tgp_s8_expired_until = 0;
   g_ag_tgp_prev_connected  = true;
   g_ag_tgp_disc_local      = 0;
   g_ag_tgp_disc_server     = 0;
   g_ag_tgp_prev_block_code = 0;
   g_ag_tgp_prev_anchor     = 0;
   g_ag_tgp_anchor_seeded   = false;
   g_ag_tgp_prev_fail_count = g_ag_history_fail_count;
   g_ag_tgp_last_s21        = 0;
   g_ag_tgp_s22_sent        = false;
   g_ag_tgp_s19_lock_sent   = false;
   g_ag_tgp_s19_day_anchor  = 0;
   g_ag_tgp_s24_sent        = false;
   g_ag_tgp_prev_write_fail = g_ag_write_fail_count;
   g_ag_tgp_s3_sent         = false;
   g_ag_tgp_dispatch_state  = 0;
   g_ag_tgp_dispatch_fails  = g_ag_history_fail_count;
   g_ag_tgp_prev_ml_active  = false;
   g_ag_tgp_prev_ml_end     = 0;
   g_ag_tgp_prev_ml_only    = false;
   g_ag_tgp_s25_pending     = false;
   g_ag_tgp_s25_end         = 0;
   g_ag_tg_halt_kind        = 0;
   g_ag_tg_halt_chain       = 0;
   g_ag_tg_init_source_mask = 0;
   g_ag_tg_init_quarantine  = 0;
   g_ag_tg_init_resumed     = false;
  }

//--- before each successful return of OnInit: the events OnInit found,
//--- with the state OnInit leaves, and the producer's starting state
void AgTgInitEvents()
  {
   if(g_ag_tg_init_resumed)
      AgTgPush(AG_TG_S15);
   if(g_ag_mutex_takeover_age > 0)
      AgTgPush(AG_TG_S18, g_ag_mutex_takeover_age);
   for(int kind = 1; kind <= 6; kind++)
      if((g_ag_tg_init_quarantine & (1 << (kind - 1))) != 0)
         AgTgPush(AG_TG_S17, kind, 2);
   g_ag_tgp_prev_state = (int)g_ag_state;
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   g_ag_verbosity = LogVerbosity;
   g_ag_login     = AccountInfoInteger(ACCOUNT_LOGIN);
   //--- build label, standing rule 7's identity channel: PTL1 names the
   //--- content of this build, the personal Telegram lock (PTL-5, Q33 (A)),
   //--- on top of the Manual Lockout and the Telegram alerts.
   AgInfo("init|build=" + AG_BUILD_LABEL + "|account=" + (string)g_ag_login + "|server=" + AccountInfoString(ACCOUNT_SERVER));
   //--- sweep state is in memory only and starts empty in every image; the
   //--- LOCKED entry resets it again so each lock episode starts from zero
   AgSweepReset();
   //--- Telegram alerts: the alert state starts afresh in every init, an in
   //--- place re-init included, and the queue is loaded after the mutex
   AgTgInitReset();
   //--- Manual Lockout: the panel's stage and any request start afresh, an
   //--- in place re-init included
   AgPanelInitReset();
   //--- the personal Telegram lock: the request value standing at init counts
   //--- as seen, so a request never crosses an init (ML-12); nothing in flight
   g_ag_tglock_seen = 0.0;
   if(!GlobalVariableGet(AgGvTgLockReq(g_ag_login), g_ag_tglock_seen))
      g_ag_tglock_seen = 0.0;
   g_ag_tglock_inflight = false;
   g_ag_tglock_stamp    = 0;

   //--- core config validation (Q4): refuse to run, visibly
   string why = "";
   if(!AgValidateLimits((int)DailyLossPercent, (int)DailyLossCurrency, why))
     {
      AgAlertEvent("refusing to run, core config invalid: " + why);
      //--- Telegram alerts (1.10): a refused start sets one GV, never the queue
      AgTgSetRefused(AgDailyLossPercentIsMember((int)DailyLossPercent) ? 2 : 1);
      return AgRefuseInit(INIT_PARAMETERS_INCORRECT, "core config invalid: " + why);
     }
   AgInfo("limits accepted|percent=" + DoubleToString(AgInputPercent(), 2)
          + "|currency=" + DoubleToString(AgInputCurrency(), 2)
          + "|raw=" + (string)(int)DailyLossPercent + "/" + (string)(int)DailyLossCurrency
          + "|both list members (D1f), effective limit is the min of the two legs");

   //--- optional config class: off plus WARN, never half-enforced
   g_weekly_enabled = WeeklyReportEnabled;
   if(LogVerbosity != AG_LOG_NORMAL && LogVerbosity != AG_LOG_VERBOSE)
     {
      g_ag_verbosity = AG_LOG_NORMAL;
      AgWarn("optional config invalid: LogVerbosity unrecognised, falling back to NORMAL");
     }

   //--- single instance (F8): live holder refuses, stale one is taken over
   if(!AgMutexAcquire())
     {
      AgAlertEvent("refusing to run: another AccountGuardian instance is live on account "
                   + (string)g_ag_login);
      AgTgSetRefused(3);
      return AgRefuseInit(INIT_FAILED, "duplicate instance: another instance holds the mutex");
     }
   g_owns_mutex = true;
   //--- Telegram alerts (1.4): the queue, right after the mutex and before any
   //--- branch that returns; a load that cannot be taken now is retried per tick
   AgTgQueueLoad();
   //--- Manual Lockout panel (ML-3, ML-15), drawn by the instance that owns
   //--- the mutex only, and hidden until the first timer tick renders it
   AgPanelCreate();

   //--- crash-loop evidence, persisted across process death (A1)
   int load_result = AgHaltLoad();
   if(load_result == 1)
      AgVerbose("no halt file, first session on this account");
   else if(load_result == 2)
      g_ag_tg_init_quarantine |= 2;   // Telegram alerts, S17 at load

   //--- Lock state file. The load is required before any write can be
   //--- legitimate: the FINAL never-loaded-never-written rule names this file
   //--- explicitly and AgStateSave refuses while g_ag_state_loaded is false.
   //--- What the file SAYS is acted on at the SYNCING exit, by the boot
   //--- derivation, which ORs this file witness with the GV witness and the
   //--- derived-history witness. It is deliberately not acted on here: a lock
   //--- conclusion belongs after history stability, not during OnInit.
   int state_result = AgStateLoad();
   if(state_result == 0)
      AgInfo("lock state file loaded|reason=" + AgLockReasonName(g_ag_state_reason)
             + "|locked_until=" + TimeToString(g_ag_state_locked_until, TIME_DATE | TIME_SECONDS)
             + "|weighed by the boot derivation at the SYNCING exit");
   else if(state_result == 1)
      AgVerbose("no lock state file, first session on this account");
   else
      AgWarn("lock state file was quarantined at load (code " + (string)state_result
             + "); a fresh CORRUPT_STATE file was written and the boot derivation"
             " will weigh it at the SYNCING exit");
   //--- Telegram alerts: the S16 lock source and the S17 quarantine at load
   if(state_result == 0 && g_ag_state_reason != AG_LOCK_NONE && g_ag_state_locked_until > TimeCurrent())
      g_ag_tg_init_source_mask |= 1;
   if(state_result == 2 || state_result == 3)
      g_ag_tg_init_quarantine |= 1;

   //--- GV lock mirror, reported beside the state file (defect 2 witness line,
   //--- ruling D2D4-2(b) of 2026-09-09): what the mirror held at the
   //--- moment OnInit read it, lock or no lock, so a zero is on the record as
   //--- a zero. A missing GV reads as 0 and prints as 1970.01.01 00:00:00.
   //--- This is a live read taken at init and it is REPORTED, never acted on:
   //--- the GV witness in AgBootDerivation reads the live GV again at the
   //--- SYNCING exit, and under the state gate in OnTimer nothing writes the
   //--- mirror between the two reads, so the two agree unless a hand cleared
   //--- it in between.
   double gv_init = 0.0;
   GlobalVariableGet(AgGvLock(), gv_init);
   AgInfo("lock GV mirror at init|raw=" + TimeToString((datetime)(long)gv_init, TIME_DATE | TIME_SECONDS)
          + "|weighed by the boot derivation at the SYNCING exit");
   if((datetime)(long)gv_init > TimeCurrent())
      g_ag_tg_init_source_mask |= 2;   // Telegram alerts, the S16 lock source

   //--- Ratchet floor (Phase 2 Stage 5). Loaded for the same reason the state
   //--- file is: AgFloorSave refuses while g_ag_floor_loaded is false, so
   //--- without this the floor could never be persisted. A floor from a prior
   //--- day loads cleanly and is simply stale, which AgFloorEffectiveLimit
   //--- declines and the first completed pass of the new day reseeds.
   int floor_result = AgFloorLoad();
   if(floor_result == 0)
      AgInfo("ratchet floor loaded|anchor="
             + TimeToString(g_ag_floor_anchor, TIME_DATE | TIME_SECONDS)
             + "|floor=" + DoubleToString(g_ag_floor_currency, 2));
   else if(floor_result == 1)
      AgVerbose("no ratchet floor file, first session on this account");
   else
     {
      AgWarn("ratchet floor file was quarantined at load (code " + (string)floor_result
             + "); it reseeds from the live limit on the next completed pass"
             " and no lock follows, the floor not being lock state");
      g_ag_tg_init_quarantine |= 4;   // Telegram alerts, S17 at load
     }

   //--- Realized peak (version 1, D6 and D3.1 FINAL 2026-08-24). Loaded for
   //--- the same reason the floor is: AgPeakSave refuses while
   //--- g_ag_peak_loaded is false, so without this the peak could never be
   //--- persisted at all. WHAT IS LOADED HERE IS A CROSS CHECK AND NEVER AN
   //--- AUTHORITY, which is the whole of D3.1: the first ACTIVE pass
   //--- reconstructs the peak from today's deal history and reconciles this
   //--- value against it, and that reconciliation decides the peak. A peak
   //--- from a prior day therefore loads cleanly and is simply stale, exactly
   //--- as a stale floor is, and needs no special handling here.
   int peak_result = AgPeakLoad();
   if(peak_result == 0)
      AgInfo("realized peak loaded|anchor="
             + TimeToString(g_ag_peak_anchor, TIME_DATE | TIME_SECONDS)
             + "|peak=" + DoubleToString(g_ag_peak_currency, 2)
             + "|source=persisted|cross-check only, the first ACTIVE pass reconciles it"
               " against a reconstruction from deal history");
   else if(peak_result == 1)
      AgVerbose("no realized peak file, first session on this account");
   else
     {
      AgWarn("realized peak file was quarantined at load (code " + (string)peak_result
             + "); it reconstructs from today's deal history on the next completed pass"
             " and no lock follows, the peak not being lock state");
      g_ag_tg_init_quarantine |= 8;   // Telegram alerts, S17 at load
     }

   //--- Manual Lockout record (ML-18, ML-19). Loaded for the same reason the
   //--- state file is, so that it can ever be written; what it says is weighed
   //--- at the SYNCING exit by the lockout's own boot witness, never here.
   int ml_result = AgManualLoad();
   if(ml_result == 0)
      AgInfo(AgManualLoadedLine(g_ag_ml_active, g_ag_ml_end));
   else if(ml_result >= 2)
      g_ag_tg_init_quarantine |= 32;   // Telegram alerts, S17 at load, kind 6
   double ml_gv_init = 0.0;
   GlobalVariableGet(AgGvManual(), ml_gv_init);
   AgInfo(AgManualGvInitLine((datetime)(long)ml_gv_init));

   double gv_halt = 0.0;
   bool   was_halted_before = (GlobalVariableGet(AgGvHaltFlag(), gv_halt) && gv_halt > 0.5);
   if(was_halted_before && !g_ag_halt_flag)
     {
      g_resumed_from_halt = true;
      GlobalVariableSet(AgGvHaltFlag(), 0.0);
      GlobalVariablesFlush();
      AgInfo("RESUMED_FROM_SAFE_HALT|halt file removed by hand, documented manual resume procedure");
      g_ag_tg_init_resumed = true;   // Telegram alerts, S15
     }

   if(g_ag_halt_flag)
     {
      AgHaltAppendSession();
      AgHaltSave();
      AgTransition(AG_STATE_SAFE_HALT, "halt flag persisted from an earlier session",
                   "reason=" + g_ag_halt_reason + "|since=" + TimeToString(g_ag_halt_time, TIME_DATE | TIME_SECONDS));
      AgAlertEvent("SAFE_HALT persists across restart: " + g_ag_halt_reason
                   + ". Delete " + AgHaltPath() + " while the EA is stopped, then restart.");
      AgRefreshBanner();
      AgArmTimer();
      g_ag_tg_halt_kind = 2;   // Telegram alerts, S3 persisted from an earlier session
      AgTgInitEvents();
      return INIT_SUCCEEDED;
     }

   AgHaltAppendSession();
   int chain = AgHaltUncleanChain(AG_CRASH_LOOP_WINDOW_SECONDS);
   if(!AgHaltSave())
      AgAlertEvent("halt file could not be written, crash-loop evidence is not durable this session");

   if(chain > AG_CRASH_LOOP_MAX_INITS)
     {
      AgEnterSafeHalt("crash loop: " + (string)chain + " consecutive unclean sessions, adjacent inits within "
                      + (string)AG_CRASH_LOOP_WINDOW_SECONDS + "s, limit " + (string)AG_CRASH_LOOP_MAX_INITS);
      AgArmTimer();
      g_ag_tg_halt_kind  = 1;   // Telegram alerts, S3 crash loop
      g_ag_tg_halt_chain = chain;
      AgTgInitEvents();
      return INIT_SUCCEEDED;
     }
   AgVerbose("crash-loop check|chain=" + (string)chain + "/" + (string)AG_CRASH_LOOP_MAX_INITS
             + " consecutive unclean, gap bound " + (string)AG_CRASH_LOOP_WINDOW_SECONDS + "s");

   AgTransition(AG_STATE_SYNCING, "boot", "weekly=" + (g_weekly_enabled ? "on" : "off")
                + "|timer=" + (string)AG_SWEEP_PERIOD_SECONDS + "s");
   AgRefreshBanner();
   AgArmTimer();
   AgTgInitEvents();
   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
//| All logic runs here (F13 FINAL). Phase 0 carries the spine only. |
//+------------------------------------------------------------------+
void OnTimer()
  {
   g_timer_ticks++;

   //--- first, unconditionally, in every state: the mutex heartbeat.
   //--- Nothing downstream may gate it. Guardian liveness is not a
   //--- function of history sync, PnL, or lock state.
   if(g_owns_mutex)
      AgMutexRefresh();

   //--- Quote-freshness measure (Phase 2 Stage 3, ruling THREE 2026-08-18).
   //--- Deliberately here rather than inside AgEvaluateActive, for two
   //--- reasons. It must keep measuring in EVERY state, including LOCKED,
   //--- since ruling THREE reads it at a breach that may follow any state
   //--- history. And AgEvaluateActive's pre-breach-tail region is required
   //--- to stay byte-identical across this stage, which a tracker inserted
   //--- there would have broken for no gain.
   //--- Purely local delta, never clock arithmetic, so it inherits nothing
   //--- from the unmeasured broker DST peg. Records only; gates nothing.
   datetime server_now_tick = AgServerNow();
   if(server_now_tick != g_ag_last_server_seen)
     {
      g_ag_last_server_seen = server_now_tick;
      g_ag_last_tick_local  = TimeLocal();   // A1/A3 clock class: a liveness measure
     }

   //--- GV lock mirror (Phase 2 Stage 4, design doc item 4). Rewritten from
   //--- the authoritative in-memory lock state every tick IN ACTIVE AND IN
   //--- LOCKED, the two states whose memory is authoritative for it, and in
   //--- no other state. THE STATE GATE, defect 2 of the fix order FINAL of
   //--- 2026-08-19, ruling D2D4-1(a) of 2026-09-09, plan
   //--- docs/FIXPLAN_PHASE3_DEFECTS_2_4_2026-09-08.md section 3.1.
   //--- THE DEFECT THIS CLOSES: a fresh image holds g_ag_locked_until at its
   //--- initialiser, 0, until AgEnterLockFromBoot runs at the SYNCING exit,
   //--- which AgHistoryStable puts on the third tick at the earliest. The
   //--- previous build wrote the mirror unconditionally, so ticks one and
   //--- two flushed 0 over the persisted value and the GV witness in
   //--- AgBootDerivation then read its own zero. Measured on both cold
   //--- boots of 2026-08-18, where the witness fired only on the one reload
   //--- that had preserved memory (decision log, defect 2 entry).
   //--- In SYNCING nothing is written, so the value the previous image left
   //--- is still there when the witness reads it. In SAFE_HALT nothing is
   //--- written, so a persisted lock's mirror outlives a halt. Within ACTIVE
   //--- and LOCKED the mirror stays SELF-HEALING against live tampering
   //--- exactly as before: a GV cleared through the terminal's Global
   //--- Variables window while the EA is alive is restored within one tick.
   //--- Expiry still clears it: AgEvaluateLocked zeroes memory, the post
   //--- expiry SYNCING occupancy writes nothing, and the first ACTIVE tick
   //--- writes 0. g_ag_state is State.mqh's own global, not a Stage 6 one.
   //--- The state FILE is deliberately not rewritten per tick; it is written
   //--- at breach, at expiry and at corruption handling only, matching the
   //--- halt file's event-triggered pattern. Deleting the file while the EA
   //--- is alive and LOCKED changes nothing, since enforcement runs from
   //--- memory and restart recovery is what the boot derivation covers.
   if(g_owns_mutex && (g_ag_state == AG_STATE_ACTIVE || g_ag_state == AG_STATE_LOCKED))
     {
      GlobalVariableSet(AgGvLock(), (double)(long)g_ag_locked_until);
      //--- ML-18 (A): the lockout's mirror, the bare end, under the same gate
      if(g_ag_ml_loaded)
         GlobalVariableSet(AgGvManual(), (double)(long)(g_ag_ml_active ? g_ag_ml_end : (datetime)0));
      GlobalVariablesFlush();
     }

   //--- second, in every state including SYNCING and SAFE_HALT:
   //--- proof of life (SPEC A3). A stuck guardian and a healthy one
   //--- must never look identical from outside. Renders last-known
   //--- state, waiting_on, and PnL numbers, i.e. this pass's own
   //--- dispatch below is what the NEXT proof-of-life line reflects.
   //--- Stage 6: sample the connection every tick, in every state. ACTIVE
   //--- already carries Q10's DEGRADED marker from inside the evaluation; the
   //--- gap this closes is SYNCING and LOCKED, where seven lines emitted
   //--- entirely offline on 2026-08-14 were indistinguishable from healthy
   //--- ones to any reader.
   g_ag_obs_connected = (bool)TerminalInfoInteger(TERMINAL_CONNECTED);
   //--- Telegram alerts, S12 in every state (rulings of 2026-10-20 and
   //--- 2026-10-21, addendum item 8): the four permission reads once per tick,
   //--- here so this tick's LIFE line and banner reflect them. Alerting only.
   AgTgPermissionRead();

   string waiting_on = AgWaitingOn();
   //--- ML-16: while the lockout governs, the condition actually waited on
   if(g_ag_state == AG_STATE_LOCKED
      && AgManualGoverns(g_ag_lock_reason != AG_LOCK_NONE, g_ag_locked_until, g_ag_ml_active, g_ag_ml_end))
      waiting_on = "expiry: TimeCurrent >= manual_end";
   string obs_note   = AgObservabilityNote();
   if(obs_note != "")
     {
      bool is_degraded_note = (StringFind(obs_note, "DEGRADED") == 0);
      if(!is_degraded_note || g_ag_state == AG_STATE_SYNCING || g_ag_state == AG_STATE_LOCKED)
         waiting_on = (waiting_on == "") ? obs_note : (waiting_on + "|" + obs_note);
     }
   string tp_note = AgTgPermissionNote();
   if(tp_note != "")
      waiting_on = (waiting_on == "") ? tp_note : (waiting_on + "|" + tp_note);
   AgProofOfLife(AgStateName(g_ag_state), AgSecondsInState(), waiting_on,
                 AG_LIFE_INTERVAL_SECONDS, AgPnlNumbersString());
   AgRefreshBanner();
   //--- Manual Lockout panel (ML-12, ML-15, ML-16): what the trader may do now,
   //--- and the remaining time. Display only; the request is applied below,
   //--- after the dispatch.
   string   ml_why      = "";
   string   ml_detail   = "";
   bool     ml_eligible = AgManualEligibility(ml_why, ml_detail);
   bool     ml_locked   = (g_ag_state == AG_STATE_LOCKED);
   datetime ml_now      = AgServerNow();
   bool     ml_governs  = ml_locked && AgManualGoverns(g_ag_lock_reason != AG_LOCK_NONE, g_ag_locked_until,
                                                       g_ag_ml_active, g_ag_ml_end);
   string   ml_ext_why  = "";
   if(!ml_eligible)
      ml_ext_why = ml_why;
   else if(g_ag_lock_reason != AG_LOCK_NONE)
      ml_ext_why = AgManualRefuseName(AG_ML_NOT_LATER);
   else if(!g_ag_ml_active || g_ag_ml_end >= AgNextDayAnchor(ml_now))
      ml_ext_why = AgManualRefuseName(AG_ML_PAST_ANCHOR);
   AgPanelRefresh(g_ag_login, ml_eligible, ml_detail, ml_locked, AgManualCurrentEnd(),
                  ml_governs ? AG_MANUAL_REASON_NAME : AgLockReasonName(g_ag_lock_reason),
                  ml_locked && ml_ext_why == "", ml_ext_why, PositionsTotal(), AgSweepCountPendings(), ml_now);
   //--- the personal Telegram lock (PTL-1): a request the alerts service wrote,
   //--- taken with the panel's eligibility and extend gate above, before the
   //--- SAFE_HALT return so a halt still answers it; it fills the panel's one
   //--- slot, applied below after the dispatch
   AgTgLockIntake(ml_eligible, ml_locked, ml_ext_why);

   //--- Telegram alerts: what the dispatch below starts from, so the producer
   //--- can tell a completed ACTIVE pass from an early return. Read by the
   //--- producer only.
   g_ag_tgp_dispatch_state = (int)g_ag_state;
   g_ag_tgp_dispatch_fails = g_ag_history_fail_count;

   if(g_ag_state == AG_STATE_SAFE_HALT)
     {
      AgTgProduce();   // Telegram alerts: SAFE_HALT ticks write the queue too
      return;   // closes nothing, sweeps nothing, no expiry: daily PnL logic never runs here
     }

   //--- per-state dispatch (A6, 4.4). LOCKED is an explicit empty case so
   //--- Phase 2 adds expiry and witness code without touching this branch.
   if(g_ag_state == AG_STATE_SYNCING)
     {
      if(AgHistoryStable(AG_HISTORY_STABLE_POLLS))
        {
         //--- Phase 2 Stage 4: boot lock derivation at the SYNCING exit.
         //--- The transition table's own structure is what guarantees a
         //--- "no breach found" conclusion can never be acted on before
         //--- stability: leaving SYNCING requires BOTH stability and no
         //--- witness firing, so an unevaluable pass simply is not yet
         //--- eligible to leave rather than being licensed to unlock.
         ENUM_AG_LOCK_REASON boot_reason = AG_LOCK_NONE;
         datetime            boot_until  = 0;
         //--- Defect 3, shape 1: carried from the derivation to the lock entry
         //--- so a lock with no loaded snapshot persists a real one.
         bool     boot_have_snapshot = false;
         datetime boot_breach_time   = 0;
         double   boot_limit         = 0.0;
         double   boot_base          = 0.0;
         int derived = AgBootDerivation(boot_reason, boot_until, boot_have_snapshot,
                                        boot_breach_time, boot_limit, boot_base);
         //--- Manual Lockout (ML-9, ML-18, ML-19): its own boot witness, weighed
         //--- after the derivation and outside it, never on a pass the
         //--- derivation could not evaluate
         datetime ml_boot_end   = 0;
         bool     ml_boot_fired = false;
         if(derived != 2)
            ml_boot_fired = AgManualBootFire(ml_boot_end);
         if(derived == 2)
           {
            g_ag_dynamic_waiting_on = "boot derivation not evaluable, retrying";
           }
         else if(derived == 1)
           {
            AgEnterLockFromBoot(boot_reason, boot_until, boot_have_snapshot,
                                boot_breach_time, boot_limit, boot_base);
            if(ml_boot_fired)
               AgManualHoldWithBootLock(ml_boot_end);
           }
         else if(ml_boot_fired)
            AgEnterManualLockFromBoot(ml_boot_end);
         else
           {
            AgTransition(AG_STATE_ACTIVE, "history stable",
                         "polls=" + (string)g_ag_stable_polls + "/" + (string)AG_HISTORY_STABLE_POLLS);
            g_ag_dynamic_waiting_on = "";
           }
        }
      else
         g_ag_dynamic_waiting_on = "polls=" + (string)g_ag_stable_polls + "/" + (string)AG_HISTORY_STABLE_POLLS;
     }
   else if(g_ag_state == AG_STATE_ACTIVE)
      AgEvaluateActive();
   else if(g_ag_state == AG_STATE_LOCKED)
     {
      //--- ML-6, ML-7: the lockout's own end first, then the one expiry path
      AgManualLockedPass();
      AgEvaluateLocked();
      //--- ENF-1(b), ENF-21(a), ENF-22(a): LOCKED is the only state whose
      //--- dispatch sweeps, on every LOCKED tick, and an expiry this pass
      //--- leaves the state so the sweep stops with it. Below the SAFE_HALT
      //--- return above and gated on the state, which is static row ENF-S3.
      if(g_ag_state == AG_STATE_LOCKED)
         AgSweepPass("timer");
      //--- ML-18 (A) while still LOCKED; the lockout's model cleared on the
      //--- tick that released the account
      if(g_ag_state == AG_STATE_LOCKED)
         AgManualHeal();
      else
         AgManualAfterExpiry();
     }

   //--- Manual Lockout (ML-10 to ML-15): the request the panel recorded,
   //--- applied after the dispatch, so this tick's breach decision comes first
   AgManualApplyPending();
   //--- the personal Telegram lock: the outcome of a Telegram request, back to the service
   AgTgLockAfterApply();

   //--- Stage 6: RESYNC entry and exit lines, edge-triggered on the flag the
   //--- Q10 reconnect-coherence gate already maintains. Placed AFTER the
   //--- dispatch so both edges are seen on the tick they happen, and written
   //--- as an observer of that flag rather than inside the gate itself, which
   //--- keeps the evaluation path untouched.
   //--- This is the answer to a measured blindness rather than a nicety: the
   //--- RESYNC window is about three seconds at a one-second timer while LIFE
   //--- lines are thirty seconds apart, so five live disconnects produced zero
   //--- RESYNC observations and the row could only ever close by luck. An
   //--- event line is not sampled and does not depend on that coincidence.
   if(g_ag_resyncing != g_ag_obs_resync_prev)
     {
      if(g_ag_resyncing)
         AgInfo("RESYNC entered|reconnect coherence gate armed, evaluation waits for"
                " history stability before the first post-disconnect breach decision");
      else
         AgInfo("RESYNC exited|history stable again, evaluation resumes");
      g_ag_obs_resync_prev = g_ag_resyncing;
     }

   //--- Telegram alerts (addendum 1.11): the producer, last in the tick, after
   //--- every dispatch and every line above it
   AgTgProduce();
  }

//+------------------------------------------------------------------+
//| Acceleration only; correctness never depends on it (F13 FINAL).  |
//| ENF-2(a): while LOCKED, a TRADE_TRANSACTION_DEAL_ADD whose deal  |
//| is an entry (DEAL_ENTRY_IN, a position opened from any source,   |
//| the mobile app included) runs one sweep pass at once instead of  |
//| waiting up to one timer tick. The guardian's own closes fire     |
//| this handler too and are filtered twice: a close is DEAL_ENTRY_  |
//| OUT, and every guardian request carries AG_SWEEP_MAGIC (ENF-19). |
//| Delivery is not guaranteed by the platform (SPEC 1), so the      |
//| timer pass remains the path correctness rests on; this pass does |
//| not advance the sweep's pass counter (ENF-10(a)). State gated,   |
//| which is the second of the two call sites static row ENF-S3      |
//| names.                                                           |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(g_ag_state != AG_STATE_LOCKED)
      return;
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;
   if(!HistoryDealSelect(trans.deal))
      return;
   if(HistoryDealGetInteger(trans.deal, DEAL_ENTRY) != DEAL_ENTRY_IN)
      return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) == AG_SWEEP_MAGIC)
      return;
   AgInfo(AgSweepAcceleratedLine(trans.deal));
   AgSweepPass("accelerated");
  }

//+------------------------------------------------------------------+
//| OnTick is unused by design (F13 FINAL).                          |
//+------------------------------------------------------------------+
void OnTick() { }

//+------------------------------------------------------------------+
//| The Manual Lockout panel's events (ML-3, ML-15). Presentation    |
//| only: a click changes the panel's own stage or records the one   |
//| request OnTimer applies (F13); nothing here decides, writes a    |
//| file or a GV, or reaches the sweep.                              |
//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   AgPanelOnEvent(id, lparam, dparam, sparam);
  }

//+------------------------------------------------------------------+
//| Clean exit marks the session clean, so routine re-inits never    |
//| accumulate toward SAFE_HALT (A1). Never touches lock state.      |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   EventKillTimer();
   //--- A model that was never loaded is never written. OnDeinit also runs
   //--- after a refused OnInit (reason 8), where the halt model is still
   //--- default-constructed empty; saving it there wiped every session
   //--- record and cleared a persisted halt flag, which the GV mirror then
   //--- read back as a human deletion. The skip is logged, never silent.
   if(g_ag_halt_loaded)
     {
      AgHaltMarkClean();
      AgHaltSave();
     }
   else
      AgInfo("deinit|halt file NOT written: the halt model was never loaded this session"
             + " (init refused before AgHaltLoad), so writing it would erase the session"
             + " history and any persisted halt flag");
   //--- Telegram alerts, TG-13 (B) read under TG-1 (B), addendum item 7: the
   //--- stop event is written after the halt clean mark and before the mutex
   //--- heartbeat is released, so a released mutex heartbeat means the stop
   //--- event is already on disk. A refused init (reason 8) owns no queue and
   //--- writes none.
   if(g_owns_mutex && g_ag_tgq_loaded && reason != REASON_INITFAILED)
     {
      AgTgDrainSweepNotes();
      AgTgAckRead();
      //--- ML-35 (1): a chart timeframe or symbol change, reason 3, sends no
      //--- stop; the queue is still written, so nothing pending is lost
      if(!AgTgSilentReason(reason))
         AgTgPush(AG_TG_S2, reason);
      AgTgQueueWrite(true);
     }
   //--- ML-35 (1): the init that follows a reason 3 change sends no start
   //--- message, and under ML-37 no S3 for a SAFE_HALT whose S3 a queue write,
   //--- the one above included, already carried. An in place re-init keeps
   //--- this global, a fresh image starts it false, and every other reason
   //--- clears it here.
   g_ag_tgp_quiet_start = AgTgSilentReason(reason);
   if(g_owns_mutex)
      AgMutexRelease();
   AgInfo("deinit|reason=" + (string)reason + "|session marked clean"
          + "|timer_armed=" + (g_timer_armed ? "1" : "0")
          + "|timer_ticks=" + (string)g_timer_ticks);
   //--- Visible refusal (ruling 2026-08-03): a refused init leaves its
   //--- dated REFUSED banner on the chart. The gate keys on the dedicated
   //--- refusal flag, never on a proxy like g_ag_halt_loaded, whose semantic
   //--- is model-loaded, not init-refused. The skip is logged, never silent.
   //--- Manual Lockout panel: its own objects only, by prefix; none were drawn
   //--- after a refused init
   AgPanelDelete();
   if(g_init_refused)
      AgInfo("deinit|banner NOT cleared: init was refused, dated REFUSED banner stays on the chart");
   else
      AgBannerClear();
  }
