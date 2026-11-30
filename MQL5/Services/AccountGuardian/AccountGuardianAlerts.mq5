//+------------------------------------------------------------------+
//| AccountGuardianAlerts.mq5                                        |
//| The alerts service of the guardian, TG-1 (B) of 2026-10-20,      |
//| design addendum docs/PLAN_TELEGRAM_ALERTS_ADDENDUM_TG1B.md.       |
//|                                                                  |
//| It reads the guardian's alert queue and the mutex heartbeat and  |
//| makes every network request: the Telegram messages, the network  |
//| heartbeat ping of the hosted check, the status command and, on   |
//| this personal edition, the Telegram lock card. THE GUARDIAN      |
//| MAKES NO NETWORK CALL AND WAITS ON NOTHING THIS SERVICE DOES. It |
//| writes no file and three global variables: the acknowledgement   |
//| AG_TGACK_<login>, which can only make the guardian forget events |
//| already sent; the refusal it has reported, AG_TGREFSEEN_<login>; |
//| and THE ONE WRITE PATH TO A LOCK, the request AG_TGLOCKREQ_      |
//| <login>, written at one site at the Lock press of a card (PTL-1, |
//| PTL-5 Q1 (A)). The guardian takes that request like a click of   |
//| its own panel, through every check the panel's request meets, so |
//| the write can only lock: the service sends no order and has no   |
//| path to an input, a limit or the state machine, and no command   |
//| can unlock, widen a limit or stop the guardian.                  |
//|                                                                  |
//| The three inputs hold secrets. No journal line carries a token, |
//| a chat id or a URL: every request's line names its class, its    |
//| HTTP code, its error and its duration only (plan 6.2.2).         |
//+------------------------------------------------------------------+
#property service
#property copyright   "AccountGuardian"
#property version     "1.00"
#property description "Alerts service of the account guardian: reads the guardian's alert queue and sends its Telegram messages, the network heartbeat ping, the reply to the status command and the Manual Lockout card of a lock text. Optional: an empty field turns its channel off and leaves the guardian unaffected."

#include <AccountGuardian/AlertQueue.mqh>
#include <AccountGuardian/AlertJson.mqh>
#include <AccountGuardian/AlertText.mqh>
#include <AccountGuardian/AlertTextEn.mqh>
#include <AccountGuardian/AlertLockText.mqh>
#include <AccountGuardian/AlertLockTextEn.mqh>

//--- TG-6 as amended by TG-1 (B): entered by the owner when the service is
//--- added. Optional class (Q4/F9 read onto the service): empty turns the
//--- channel off, malformed turns it off with one WARN.
input string TelegramToken       = "";   // Telegram bot token (empty: Telegram off)
input string TelegramChatId      = "";   // Telegram chat id (empty: Telegram off)
input string NetworkHeartbeatUrl = "";   // Hosted check ping URL (empty: network heartbeat off)
//--- the language of every Telegram text, read once at the start: English, the default, or
//--- Hebrew; a value outside the list reads as English with one WARN, Telegram stays on
input ENUM_AG_TG_LANGUAGE TelegramLanguage = AG_TG_LANG_ENGLISH;   // Alert language

//--- compile time constants, never inputs (the AG_MUTEX_STALE precedent)
#define AG_SVC_BUILD_LABEL       "PTL1"
#define AG_SVC_TIMEOUT_MS        2000   // every request (plan 6.1.4)
#define AG_SVC_FINAL_TIMEOUT_MS  1500   // the one attempt at a terminal close (TG-13 (B))
#define AG_SVC_SEND_GAP          3      // seconds between two messages (plan 6.4.5)
#define AG_SVC_PING_SECONDS      60     // TG-2.2
#define AG_SVC_POLL_SECONDS      10     // the idle poll, PTL-5 Q6 (A); TG-14 reopened on this edition (PTL-0)
//--- the Telegram lock, section 16 of the plan of the personal Telegram lock
#define AG_SVC_CARD_POLL_SECONDS 2      // the poll while a card or its review is open, Q7 (A)
#define AG_SVC_CARD_BACKOFF_MAX  10     // a failed poll's backoff cap while a card is open (section 4)
#define AG_SVC_CARD_SECONDS      120    // the card's choice stage, from its send (Q9 (A))
#define AG_SVC_REVIEW_SECONDS    60     // a review, from its opening (Q9 (A), ML-15)
#define AG_SVC_ARM_SECONDS       3      // Lock is added this long after the review opens (Q17 (A), ML-40)
#define AG_SVC_RESULT_SECONDS    20     // the guardian's answer is awaited this long after the write (Q14 (A))
#define AG_SVC_STATUS_DAILY_HOUR 8      // the status slot sent in every state (Q21 (C), Q22 (B))
#define AG_SVC_HOLD_SECONDS      60     // the in place restart merge (plan 6.4.3)
#define AG_SVC_RELEASE_GRACE     5      // a release with no stop event (item 4)
#define AG_SVC_START_GRACE       60     // not running, at the service's start (item 4)
#define AG_SVC_COMMAND_MAX_AGE   120    // a command older than this is ignored (item 5)
#define AG_SVC_DEDUP_SECONDS     300    // plan 6.4.2
#define AG_SVC_DATA_OLD          90     // the status message's age line (item 2)
#define AG_SVC_DELAY_SECONDS     60     // the delay line (plan 5)
#define AG_SVC_S11_SECONDS       60     // the S11 notice after this much failure
#define AG_SVC_BACKOFF_MAX       300    // failure backoff cap (plan 6.1.3)
#define AG_SVC_PING_LOG_SECONDS  30     // a ping success journaled at most this often

//--- the guardian's liveness as the service reads AG_HB_<login> (item 4)
#define AG_SVC_LIVE_UNKNOWN  -1
#define AG_SVC_LIVE_FRESH     0
#define AG_SVC_LIVE_STALE     1
#define AG_SVC_LIVE_RELEASED  2
#define AG_SVC_LIVE_MISSING   3

//--- the inputs as checked at the start
bool     g_svc_tg_on        = false;
bool     g_svc_ping_on      = false;
bool     g_svc_cmd_on       = false;
datetime g_svc_started      = 0;      // local clock
long     g_svc_login        = -1;
bool     g_svc_hebrew       = false;   // the language input, read once in OnStart
string   g_svc_commands[];             // every accepted command text, built in OnStart
int      g_svc_command_count = 0;

//--- the queue as last read, and the acknowledgement
long         g_svc_ack          = 0;
long         g_svc_enq_upto     = 0;  // the highest seq sent, merged, suppressed or converted
bool         g_svc_have_snap    = false;
AgTgSnapshot g_svc_snap;
string       g_svc_snap_build   = "";
AgTgEvent    g_svc_events[];          // the unacknowledged events of the last good read
int          g_svc_event_count  = 0;
long         g_svc_last_s2_local = 0; // local_t of the newest stop event seen
long         g_svc_consumed[];        // S1 or S16 seqs merged into a restarted message
int          g_svc_consumed_count = 0;

//--- the in place restart hold (TG-13 (B) read under TG-1 (B), item 7)
bool     g_svc_hold         = false;
long     g_svc_hold_seq     = 0;
long     g_svc_hold_until   = 0;      // local clock

//--- a refusal read this loop, reported after the conversion step
bool     g_svc_refusal_new  = false;
int      g_svc_refusal_code = 0;
long     g_svc_refusal_local = 0;

//--- the messages waiting to be sent, first in first out, parallel arrays
string   g_out_text[];
string   g_out_cls[];
long     g_out_seq[];       // the seq the journal line names, 0 for a service message
long     g_out_ack[];       // the acknowledgement this message carries, 0 for none
long     g_out_local[];     // the event's local time, for the delay line
long     g_out_notkept[];
long     g_out_heldback[];
bool     g_out_silent[];    // sent with disable_notification (Q23 (B)), set by AgTgSilent at the enqueue
int      g_out_count = 0;

//--- sending
datetime g_svc_next_send    = 0;
datetime g_svc_retry_until  = 0;      // a 429 window
datetime g_svc_backoff_until = 0;
int      g_svc_fail_count   = 0;
datetime g_svc_fail_since   = 0;      // the first failure of an outage, 0 when none

//--- the network heartbeat and the command
datetime g_svc_last_ping    = 0;
datetime g_svc_last_ping_log = 0;
datetime g_svc_last_poll    = 0;
int      g_svc_poll_fails   = 0;      // failed or unparsed polls in a row (section 4 of the Telegram lock)
long     g_svc_offset       = 0;

//--- the Telegram lock (PTL-1, PTL-5), the service's side: the lock texts, the
//--- session number every button names, and the requests of the card waiting
//--- for the network, first in first out
string   g_svc_lock_texts[];           // every accepted lock text, built in OnStart
int      g_svc_lock_text_count = 0;
long     g_svc_session      = 0;      // TimeLocal at OnStart, ten digits (16.3)
#define AG_SVC_OP_ANSWER 1            // an answer to a press
#define AG_SVC_OP_CARD   2            // the card's send
#define AG_SVC_OP_EDIT   3            // an edit of the card
int      g_op_kind[];
string   g_op_text[];                 // the answer's text, or the card's text
string   g_op_ref[];                  // the callback id of an answer
string   g_op_keys[];                 // the inline keyboard of a send or an edit, as JSON
int      g_op_card[];                 // the card a send or an edit belongs to
int      g_op_count = 0;
//--- the card, in memory only: a restart or a login change kills it (Q9 (A));
//--- every timer counts on GetTickCount64, so a step of the wall clock moves none (16.4)
#define AG_SVC_FROZEN_SECONDS 120     // the server clock not moving this long reads as frozen (AG_QUOTE_FROZEN_SECONDS)
#define AG_SVC_VERDICT_WAIT_MS 5000   // a lock's verdict waits this long for the guardian's figures
int      g_svc_card_next    = 0;      // the last card number of this session
int      g_svc_card_id      = 0;      // the open card, 0 when none
int      g_svc_card_stage   = AG_TGLOCK_STAGE_NONE;
ulong    g_svc_card_opened  = 0;      // the tick count at the card's send
ulong    g_svc_card_review  = 0;      // at the review's opening
int      g_svc_card_form    = 0;      // the choice: AG_TGLOCK_FORM_DURATION or AG_TGLOCK_FORM_END_OF_DAY
int      g_svc_card_p       = 0;      // its minutes, or the day number of the anchor the review showed
long     g_svc_card_length  = 0;      // the length the review showed, seconds
datetime g_svc_card_end     = 0;      // the end the review showed, server time
datetime g_svc_card_local_end = 0;    // the same end on the computer's clock
string   g_svc_card_used    = "|";    // the buttons used, as |15|BACK|
//--- the request written at a Lock press, followed to its verdict whatever
//--- happens to its card meanwhile: a new lock text closes the card, never the
//--- request, so a refusal or no answer is always heard (Q14 (A)). One request
//--- is in flight at a time; a login change ends it, its result out of reach.
long     g_svc_req_stamp    = 0;      // T of the request in flight, 0 when none
int      g_svc_req_card     = 0;      // the card that wrote it
long     g_svc_req_msg      = 0;      // that card's message id, for the verdict edit
ulong    g_svc_req_sent     = 0;      // the tick count at the write
int      g_svc_req_code     = 0;      // the guardian's result code, 0 while none came
ulong    g_svc_req_code_at  = 0;      // the tick count when it came
datetime g_svc_req_prev_until = 0;    // the guardian's effective end before the press
datetime g_svc_req_est_end  = 0;      // the end the request asks for, as the service reckons it at the press
int      g_svc_msg_card     = 0;      // the card whose message id is known
long     g_svc_msg_id       = 0;      // that card's message id
bool     g_svc_late_sent    = false;  // the late press message of this start has gone (Q11 (B))
datetime g_svc_server_seen  = 0;      // the server clock as last seen, and the tick count it last moved
ulong    g_svc_server_moved = 0;

//--- the guardian's liveness
int      g_svc_live         = AG_SVC_LIVE_UNKNOWN;
datetime g_svc_live_since   = 0;      // local, when this liveness began
bool     g_svc_seen_fresh   = false;  // seen fresh at least once this session
double   g_svc_last_fresh_hb = 0.0;   // the mutex heartbeat value last seen fresh
double   g_svc_live_id      = 0.0;    // the instance id when the episode began
bool     g_svc_alerted      = false;  // the episode's alert has gone

//--- the status schedule and the summary
long     g_svc_last_slot    = 0;
long     g_svc_s14_anchor   = 0;
double   g_svc_s14_peak     = 0.0;
long     g_svc_lock_times[];
int      g_svc_lock_count   = 0;

//--- the suppression of plan 6.4.2
string   g_dd_key[];
datetime g_dd_time[];
int      g_dd_count         = 0;
string   g_dd_cls[];
long     g_dd_held[];
int      g_dd_cls_count     = 0;

//+------------------------------------------------------------------+
//| SMALL HELPERS                                                    |
//+------------------------------------------------------------------+
string AgSvcLiveName(const int live)
  {
   switch(live)
     {
      case AG_SVC_LIVE_FRESH:    return "fresh";
      case AG_SVC_LIVE_STALE:    return "stale";
      case AG_SVC_LIVE_RELEASED: return "released";
      case AG_SVC_LIVE_MISSING:  return "missing";
     }
   return "unknown";
  }

string AgSvcBuildLine()
  {
   if(g_svc_have_snap && g_svc_snap_build != "" && g_svc_snap_build != AG_SVC_BUILD_LABEL)
      return "build=" + g_svc_snap_build + "|service=" + AG_SVC_BUILD_LABEL;
   return "build=" + AG_SVC_BUILD_LABEL;
  }

//--- F9: the build line of a class that carries one, else none
string AgSvcBuildLineOf(const string cls) { return AgTgCarriesBuild(cls) ? AgSvcBuildLine() : ""; }

//+------------------------------------------------------------------+
//| THE LANGUAGE SWITCH. Every renderer the service calls goes       |
//| through one wrapper here, which takes the Hebrew or the English  |
//| twin by the input TelegramLanguage. The block follows the        |
//| signatures of AlertText.mqh.                                     |
//+------------------------------------------------------------------+

string AgSvcTextS1(const AgTgCommon &c, const double percent, const double currency, const double enforced, const string cur)
  {
   return g_svc_hebrew ? AgTgTextS1(c, percent, currency, enforced, cur)
                       : AgTgEnTextS1(c, percent, currency, enforced, cur);
  }

string AgSvcTextS1Restarted(const AgTgCommon &c, const int reason)
  {
   return g_svc_hebrew ? AgTgTextS1Restarted(c, reason)
                       : AgTgEnTextS1Restarted(c, reason);
  }

string AgSvcTextS2(const AgTgCommon &c, const int reason)
  {
   return g_svc_hebrew ? AgTgTextS2(c, reason)
                       : AgTgEnTextS2(c, reason);
  }

string AgSvcTextS3Refused(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS3Refused(c)
                       : AgTgEnTextS3Refused(c);
  }

string AgSvcTextS3Second(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS3Second(c)
                       : AgTgEnTextS3Second(c);
  }

string AgSvcTextS3Crash(const AgTgCommon &c, const long chain, const long window_seconds)
  {
   return g_svc_hebrew ? AgTgTextS3Crash(c, chain, window_seconds)
                       : AgTgEnTextS3Crash(c, chain, window_seconds);
  }

string AgSvcTextS3Persisted(const AgTgCommon &c, const datetime halt_time)
  {
   return g_svc_hebrew ? AgTgTextS3Persisted(c, halt_time)
                       : AgTgEnTextS3Persisted(c, halt_time);
  }

string AgSvcTextS4(const AgTgCommon &c, const int kind, const datetime until, const double percent, const double currency, const double pnl_at_lock, const long positions, const long pendings, const string cur)
  {
   return g_svc_hebrew ? AgTgTextS4(c, kind, until, percent, currency, pnl_at_lock, positions, pendings, cur)
                       : AgTgEnTextS4(c, kind, until, percent, currency, pnl_at_lock, positions, pendings, cur);
  }

string AgSvcTextS4Peak(const AgTgCommon &c, const datetime until, const double peak, const double threshold, const double pnl_at_lock, const long positions, const long pendings, const string cur)
  {
   return g_svc_hebrew ? AgTgTextS4Peak(c, until, peak, threshold, pnl_at_lock, positions, pendings, cur)
                       : AgTgEnTextS4Peak(c, until, peak, threshold, pnl_at_lock, positions, pendings, cur);
  }

string AgSvcTextS5(const AgTgCommon &c, const datetime end, const datetime anchor, const long length, const long positions, const long pendings)
  {
   return g_svc_hebrew ? AgTgTextS5(c, end, anchor, length, positions, pendings)
                       : AgTgEnTextS5(c, end, anchor, length, positions, pendings);
  }

string AgSvcTextS6C(const AgTgCommon &c, const long closed, const long deleted, const long attempts, const long failures, const long seconds)
  {
   return g_svc_hebrew ? AgTgTextS6C(c, closed, deleted, attempts, failures, seconds)
                       : AgTgEnTextS6C(c, closed, deleted, attempts, failures, seconds);
  }

string AgSvcTextS6H(const AgTgCommon &c, const ulong ticket, const bool is_order, const int reason, const string symbol, const datetime next_open, const long hard_stop, const long rearm_seconds)
  {
   return g_svc_hebrew ? AgTgTextS6H(c, ticket, is_order, reason, symbol, next_open, hard_stop, rearm_seconds)
                       : AgTgEnTextS6H(c, ticket, is_order, reason, symbol, next_open, hard_stop, rearm_seconds);
  }

string AgSvcTextS6F(const AgTgCommon &c, const ulong ticket, const bool is_order, const string symbol)
  {
   return g_svc_hebrew ? AgTgTextS6F(c, ticket, is_order, symbol)
                       : AgTgEnTextS6F(c, ticket, is_order, symbol);
  }

string AgSvcTextS7(const AgTgCommon &c, const ulong ticket, const string symbol, const long attempt)
  {
   return g_svc_hebrew ? AgTgTextS7(c, ticket, symbol, attempt)
                       : AgTgEnTextS7(c, ticket, symbol, attempt);
  }

string AgSvcTextS8Released(const AgTgCommon &c, const datetime expired, const double new_limit)
  {
   return g_svc_hebrew ? AgTgTextS8Released(c, expired, new_limit)
                       : AgTgEnTextS8Released(c, expired, new_limit);
  }

string AgSvcTextS8Again(const AgTgCommon &c, const datetime until)
  {
   return g_svc_hebrew ? AgTgTextS8Again(c, until)
                       : AgTgEnTextS8Again(c, until);
  }

string AgSvcTextS9(const AgTgCommon &c, const long level, const double room)
  {
   return g_svc_hebrew ? AgTgTextS9(c, level, room)
                       : AgTgEnTextS9(c, level, room);
  }

string AgSvcTextS10(const AgTgCommon &c, const datetime lost, const datetime back, const long gap)
  {
   return g_svc_hebrew ? AgTgTextS10(c, lost, back, gap)
                       : AgTgEnTextS10(c, lost, back, gap);
  }

string AgSvcTextS11(const AgTgCommon &c, const datetime from_local, const datetime to_local, const long held)
  {
   return g_svc_hebrew ? AgTgTextS11(c, from_local, to_local, held)
                       : AgTgEnTextS11(c, from_local, to_local, held);
  }

string AgSvcTextS12Blocked(const AgTgCommon &c, const int code)
  {
   return g_svc_hebrew ? AgTgTextS12Blocked(c, code)
                       : AgTgEnTextS12Blocked(c, code);
  }

string AgSvcTextS12Restored(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS12Restored(c)
                       : AgTgEnTextS12Restored(c);
  }

string AgSvcTextS14(const AgTgCommon &c, const datetime day_anchor, const double closed_result, const double peak, const long locks, const double new_limit)
  {
   return g_svc_hebrew ? AgTgTextS14(c, day_anchor, closed_result, peak, locks, new_limit)
                       : AgTgEnTextS14(c, day_anchor, closed_result, peak, locks, new_limit);
  }

string AgSvcTextS15(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS15(c)
                       : AgTgEnTextS15(c);
  }

string AgSvcTextS16(const AgTgCommon &c, const datetime until, const int reason, const int mask, const long positions, const long pendings, const int restart_reason)
  {
   return g_svc_hebrew ? AgTgTextS16(c, until, reason, mask, positions, pendings, restart_reason)
                       : AgTgEnTextS16(c, until, reason, mask, positions, pendings, restart_reason);
  }

string AgSvcTextS17(const AgTgCommon &c, const int kind, const int how)
  {
   return g_svc_hebrew ? AgTgTextS17(c, kind, how)
                       : AgTgEnTextS17(c, kind, how);
  }

string AgSvcTextS18(const AgTgCommon &c, const long seconds)
  {
   return g_svc_hebrew ? AgTgTextS18(c, seconds)
                       : AgTgEnTextS18(c, seconds);
  }

string AgSvcTextS19Locked(const AgTgCommon &c, const int which, const double percent, const double currency, const double snap, const string cur)
  {
   return g_svc_hebrew ? AgTgTextS19Locked(c, which, percent, currency, snap, cur)
                       : AgTgEnTextS19Locked(c, which, percent, currency, snap, cur);
  }

string AgSvcTextS19Raise(const AgTgCommon &c, const double live, const double enforced)
  {
   return g_svc_hebrew ? AgTgTextS19Raise(c, live, enforced)
                       : AgTgEnTextS19Raise(c, live, enforced);
  }

string AgSvcTextS20(const AgTgCommon &c, const long jump)
  {
   return g_svc_hebrew ? AgTgTextS20(c, jump)
                       : AgTgEnTextS20(c, jump);
  }

string AgSvcTextS21(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS21(c)
                       : AgTgEnTextS21(c);
  }

string AgSvcTextS22(const AgTgCommon &c, const long seconds, const int why)
  {
   return g_svc_hebrew ? AgTgTextS22(c, seconds, why)
                       : AgTgEnTextS22(c, seconds, why);
  }

string AgSvcTextS24(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgTextS24(c)
                       : AgTgEnTextS24(c);
  }

string AgSvcTextS25(const AgTgCommon &c, const int outcome, const datetime end, const datetime until, const int reason)
  {
   return g_svc_hebrew ? AgTgTextS25(c, outcome, end, until, reason)
                       : AgTgEnTextS25(c, outcome, end, until, reason);
  }

string AgSvcTextStatus(const AgTgCommon &c, const long hb_age, const long data_age, const datetime until)
  {
   return g_svc_hebrew ? AgTgTextStatus(c, hb_age, data_age, until)
                       : AgTgEnTextStatus(c, hb_age, data_age, until);
  }

string AgSvcTextNotResponding(const AgTgCommon &c, const long seconds, const bool not_recorded, const bool ping_on)
  {
   return g_svc_hebrew ? AgTgTextNotResponding(c, seconds, not_recorded, ping_on)
                       : AgTgEnTextNotResponding(c, seconds, not_recorded, ping_on);
  }

string AgSvcTextNotRunning(const AgTgCommon &c, const long seconds)
  {
   return g_svc_hebrew ? AgTgTextNotRunning(c, seconds)
                       : AgTgEnTextNotRunning(c, seconds);
  }

string AgSvcTextRespondsAgain(const AgTgCommon &c, const long gap)
  {
   return g_svc_hebrew ? AgTgTextRespondsAgain(c, gap)
                       : AgTgEnTextRespondsAgain(c, gap);
  }

string AgSvcFinish(const string text, const long not_kept, const long held_back, const long delay_seconds, const string build_line)
  {
   return g_svc_hebrew ? AgTgFinish(text, not_kept, held_back, delay_seconds, build_line)
                       : AgTgEnFinish(text, not_kept, held_back, delay_seconds, build_line);
  }

//+------------------------------------------------------------------+
//| THE LANGUAGE SWITCH OF THE TELEGRAM LOCK: the texts of           |
//| AlertLockText.mqh or AlertLockTextEn.mqh, by the same input      |
//| (PTL-5 Q19 (A)).                                                 |
//+------------------------------------------------------------------+
string AgSvcLockTextCard(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgLockTextCard(c) : AgTgEnLockTextCard(c);
  }

string AgSvcLockTextReview(const AgTgCommon &c, const int form, const long length, const datetime end,
                           const datetime local_end, const long positions, const long pendings,
                           const bool frozen, const datetime locked_until, const bool armed)
  {
   return g_svc_hebrew ? AgTgLockTextReview(c, form, length, end, local_end, positions, pendings, frozen,
                                            locked_until, armed, AG_SVC_ARM_SECONDS)
                       : AgTgEnLockTextReview(c, form, length, end, local_end, positions, pendings, frozen,
                                              locked_until, armed, AG_SVC_ARM_SECONDS);
  }

string AgSvcLockTextSent(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgLockTextSent(c, AG_SVC_RESULT_SECONDS) : AgTgEnLockTextSent(c, AG_SVC_RESULT_SECONDS);
  }

string AgSvcLockTextLocked(const AgTgCommon &c, const datetime end)
  {
   return g_svc_hebrew ? AgTgLockTextLocked(c, end) : AgTgEnLockTextLocked(c, end);
  }

string AgSvcLockTextExtended(const AgTgCommon &c, const datetime end)
  {
   return g_svc_hebrew ? AgTgLockTextExtended(c, end) : AgTgEnLockTextExtended(c, end);
  }

string AgSvcLockTextRefused(const AgTgCommon &c, const int code)
  {
   return g_svc_hebrew ? AgTgLockTextRefused(c, code) : AgTgEnLockTextRefused(c, code);
  }

string AgSvcLockTextNoAnswer(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgLockTextNoAnswer(c, AG_SVC_RESULT_SECONDS) : AgTgEnLockTextNoAnswer(c, AG_SVC_RESULT_SECONDS);
  }

string AgSvcLockTextTimedOut(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgLockTextTimedOut(c) : AgTgEnLockTextTimedOut(c);
  }

string AgSvcLockTextNotAvailable(const AgTgCommon &c, const int why)
  {
   return g_svc_hebrew ? AgTgLockTextNotAvailable(c, why) : AgTgEnLockTextNotAvailable(c, why);
  }

string AgSvcLockTextButton(const string action)
  {
   return g_svc_hebrew ? AgTgLockTextButton(action) : AgTgEnLockTextButton(action);
  }

string AgSvcLockTextAnswer(const int which)
  {
   return g_svc_hebrew ? AgTgLockTextAnswer(which) : AgTgEnLockTextAnswer(which);
  }

string AgSvcLockTextOldPress(const AgTgCommon &c)
  {
   return g_svc_hebrew ? AgTgLockTextOldPress(c) : AgTgEnLockTextOldPress(c);
  }

//--- F4: the sign of the account currency, read when a message is rendered
string AgSvcCurrency() { return AgTgCurrencySign(AccountInfoString(ACCOUNT_CURRENCY)); }

//--- the common lines of an event, from the event's own figures; the open
//--- positions (R4) and the currency sign (R3) are the service's own reads,
//--- taken as the message is rendered
void AgSvcCommonFromEvent(const AgTgEvent &e, AgTgCommon &c)
  {
   c.login    = g_svc_login;
   c.server_t = (datetime)e.server_t;
   c.balance  = e.balance;
   c.equity   = e.equity;
   c.pnl      = e.pnl;
   c.limit    = e.limit;
   c.pnl_mode = e.pnl_mode;
   c.state    = e.state;
   c.open_pos = PositionsTotal();   // positions only, pending orders not counted
   c.cur      = AgSvcCurrency();
  }

//--- the common lines of a service message: the guardian's last figures when
//--- it runs, else the service's own read, the day's result not computed; the
//--- open positions and the currency sign always the service's own reads
void AgSvcCommonNow(AgTgCommon &c, const bool guardian_runs)
  {
   c.login    = g_svc_login;
   c.server_t = TimeCurrent();
   c.open_pos = PositionsTotal();   // positions only, pending orders not counted
   c.cur      = AgSvcCurrency();
   if(guardian_runs && g_svc_have_snap)
     {
      c.balance  = g_svc_snap.balance;
      c.equity   = g_svc_snap.equity;
      c.pnl      = g_svc_snap.pnl;
      c.limit    = g_svc_snap.limit;
      c.pnl_mode = g_svc_snap.pnl_mode;
      c.state    = g_svc_snap.state;
      return;
     }
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   c.balance  = balance;
   c.equity   = balance + AgFloating();   // never an ACCOUNT_EQUITY read (D2D4-4(a))
   c.pnl      = 0.0;
   c.limit    = 0.0;
   c.pnl_mode = AG_TG_PNL_NONE;
   c.state    = AG_TG_STATE_NOT_RUNNING;
  }

//--- the symbol of a ticket, for the symbol line of S6 and S7; "" when unknown
string AgSvcSymbolOf(const ulong ticket, const bool is_order)
  {
   if(!is_order)
     {
      if(PositionSelectByTicket(ticket))
         return PositionGetString(POSITION_SYMBOL);
      if(HistorySelectByPosition(ticket))
        {
         int n = HistoryDealsTotal();
         for(int i = 0; i < n; i++)
           {
            ulong deal = HistoryDealGetTicket(i);
            if(deal > 0)
               return HistoryDealGetString(deal, DEAL_SYMBOL);
           }
        }
      return "";
     }
   if(OrderSelect(ticket))
      return OrderGetString(ORDER_SYMBOL);
   if(HistoryOrderSelect(ticket))
      return HistoryOrderGetString(ticket, ORDER_SYMBOL);
   return "";
  }

bool AgSvcConsumed(const long seq)
  {
   for(int i = 0; i < g_svc_consumed_count; i++)
      if(g_svc_consumed[i] == seq)
         return true;
   return false;
  }

void AgSvcConsume(const long seq)
  {
   ArrayResize(g_svc_consumed, g_svc_consumed_count + 1);
   g_svc_consumed[g_svc_consumed_count] = seq;
   g_svc_consumed_count++;
  }

//--- write the acknowledgement: only ever forward
void AgSvcAck(const long seq)
  {
   if(seq <= g_svc_ack)
      return;
   g_svc_ack = seq;
   GlobalVariableSet(AgGvTgAck(g_svc_login), (double)g_svc_ack);
   GlobalVariablesFlush();
  }

//--- an event handled without a message of its own: the last waiting message
//--- carries its acknowledgement, or, with none waiting, it is acknowledged now
void AgSvcAdvance(const long seq)
  {
   if(g_out_count > 0)
     {
      if(g_out_ack[g_out_count - 1] < seq)
         g_out_ack[g_out_count - 1] = seq;
      return;
     }
   AgSvcAck(seq);
  }

//--- the account protected now, the guardian fresh and ACTIVE or LOCKED (PTL-5 Q21 (C))
bool AgSvcProtected()
  {
   return AgTgProtected(g_svc_live == AG_SVC_LIVE_FRESH && g_svc_have_snap,
                        g_svc_have_snap ? g_svc_snap.state : AG_TG_STATE_NOT_RUNNING);
  }

//--- variant is x[0] of an event, for the silent rule of Q23 (B), 0 otherwise
void AgSvcEnqueue(const string text, const string cls, const long seq, const long ack,
                  const long event_local, const long not_kept, const long held_back, const int variant = 0)
  {
   if(!g_svc_tg_on)
      return;   // Telegram off: nothing waits, nothing piles up in memory
   ArrayResize(g_out_text, g_out_count + 1);
   ArrayResize(g_out_cls, g_out_count + 1);
   ArrayResize(g_out_seq, g_out_count + 1);
   ArrayResize(g_out_ack, g_out_count + 1);
   ArrayResize(g_out_local, g_out_count + 1);
   ArrayResize(g_out_notkept, g_out_count + 1);
   ArrayResize(g_out_heldback, g_out_count + 1);
   ArrayResize(g_out_silent, g_out_count + 1);
   g_out_text[g_out_count]     = text;
   g_out_cls[g_out_count]      = cls;
   g_out_seq[g_out_count]      = seq;
   g_out_ack[g_out_count]      = ack;
   g_out_local[g_out_count]    = event_local;
   g_out_notkept[g_out_count]  = not_kept;
   g_out_heldback[g_out_count] = held_back;
   g_out_silent[g_out_count]   = AgTgSilent(cls, variant, AgSvcProtected());
   g_out_count++;
  }

void AgSvcDropFirst()
  {
   for(int i = 1; i < g_out_count; i++)
     {
      g_out_text[i - 1]     = g_out_text[i];
      g_out_cls[i - 1]      = g_out_cls[i];
      g_out_seq[i - 1]      = g_out_seq[i];
      g_out_ack[i - 1]      = g_out_ack[i];
      g_out_local[i - 1]    = g_out_local[i];
      g_out_notkept[i - 1]  = g_out_notkept[i];
      g_out_heldback[i - 1] = g_out_heldback[i];
      g_out_silent[i - 1]   = g_out_silent[i];
     }
   g_out_count--;
   ArrayResize(g_out_text, g_out_count);
   ArrayResize(g_out_cls, g_out_count);
   ArrayResize(g_out_seq, g_out_count);
   ArrayResize(g_out_ack, g_out_count);
   ArrayResize(g_out_local, g_out_count);
   ArrayResize(g_out_notkept, g_out_count);
   ArrayResize(g_out_heldback, g_out_count);
   ArrayResize(g_out_silent, g_out_count);
  }

//+------------------------------------------------------------------+
//| SUPPRESSION, plan 6.4.2: the same class and key within 300 s is  |
//| suppressed and counted, and the count rides on the next message  |
//| of that class. Only the noisy classes take part: a start, a      |
//| stop, a lock, a release, a halt and a refusal always go.         |
//+------------------------------------------------------------------+
int AgSvcDedupClass(const string cls)
  {
   for(int i = 0; i < g_dd_cls_count; i++)
      if(g_dd_cls[i] == cls)
         return i;
   ArrayResize(g_dd_cls, g_dd_cls_count + 1);
   ArrayResize(g_dd_held, g_dd_cls_count + 1);
   g_dd_cls[g_dd_cls_count]  = cls;
   g_dd_held[g_dd_cls_count] = 0;
   g_dd_cls_count++;
   return g_dd_cls_count - 1;
  }

//--- true when the key was sent within the window, the class counted
bool AgSvcSuppressed(const string cls, const string key, const datetime now)
  {
   for(int i = 0; i < g_dd_count; i++)
      if(g_dd_key[i] == key)
        {
         if(now - g_dd_time[i] < AG_SVC_DEDUP_SECONDS)
           {
            g_dd_held[AgSvcDedupClass(cls)]++;
            return true;
           }
         g_dd_time[i] = now;
         return false;
        }
   ArrayResize(g_dd_key, g_dd_count + 1);
   ArrayResize(g_dd_time, g_dd_count + 1);
   g_dd_key[g_dd_count]  = key;
   g_dd_time[g_dd_count] = now;
   g_dd_count++;
   return false;
  }

long AgSvcTakeHeld(const string cls)
  {
   int i = AgSvcDedupClass(cls);
   long held = g_dd_held[i];
   g_dd_held[i] = 0;
   return held;
  }

//--- the suppression key of an event, "" for a class that always goes
string AgSvcDedupKey(const AgTgEvent &e)
  {
   switch(e.code)
     {
      case AG_TG_S6H: return "S6H|" + AgTgNum(e.x[0]);
      case AG_TG_S10: return "S10";
      case AG_TG_S12: return "S12|" + AgTgNum(e.x[0]) + "|" + AgTgNum(e.x[1]);
      case AG_TG_S17: return "S17|" + AgTgNum(e.x[0]) + "|" + AgTgNum(e.x[1]) + "|"
                             + TimeToString((datetime)e.local_t, TIME_DATE);
      case AG_TG_S19: return "S19|" + AgTgNum(e.x[0]);
      case AG_TG_S20: return "S20";
      case AG_TG_S21: return "S21";
      case AG_TG_S22: return "S22";
      case AG_TG_S24: return "S24";
     }
   return "";
  }

//+------------------------------------------------------------------+
//| RENDERING ONE EVENT. The words are the wrappers'; the figures    |
//| are the event's, the symbol the service's own read.              |
//+------------------------------------------------------------------+
string AgSvcRender(const AgTgEvent &e)
  {
   AgTgCommon c;
   AgSvcCommonFromEvent(e, c);
   switch(e.code)
     {
      case AG_TG_S1:
         return AgSvcTextS1(c, e.x[0], e.x[1], e.x[3], AgSvcCurrency());
      case AG_TG_S2:
         return AgSvcTextS2(c, (int)e.x[0]);
      case AG_TG_S3:
         if((int)e.x[0] == 1)
            return AgSvcTextS3Crash(c, (long)e.x[2], (long)e.x[3]);
         return AgSvcTextS3Persisted(c, (datetime)(long)e.x[1]);
      case AG_TG_S4:
         if((int)e.x[0] == 4)
            return AgSvcTextS4Peak(c, (datetime)(long)e.x[1], e.x[5], e.x[5] - e.x[2], e.pnl,
                                  (long)e.x[6], (long)e.x[7], AgSvcCurrency());
         return AgSvcTextS4(c, (int)e.x[0], (datetime)(long)e.x[1], e.x[3], e.x[4], e.pnl,
                           (long)e.x[6], (long)e.x[7], AgSvcCurrency());
      case AG_TG_S5:
         return AgSvcTextS5(c, (datetime)(long)e.x[0], (datetime)(long)e.x[1], (long)e.x[2], (long)e.x[3],
                           (long)e.x[4]);
      case AG_TG_S6C:
         return AgSvcTextS6C(c, (long)e.x[0], (long)e.x[1], (long)e.x[2], (long)e.x[3], (long)e.x[4]);
      case AG_TG_S6H:
         return AgSvcTextS6H(c, (ulong)e.x[0], e.x[1] > 0.5, (int)e.x[2],
                            AgSvcSymbolOf((ulong)e.x[0], e.x[1] > 0.5), (datetime)(long)e.x[3],
                            AG_SWEEP_HARD_STOP, AG_SWEEP_REARM_PASSES);
      case AG_TG_S6F:
         return AgSvcTextS6F(c, (ulong)e.x[0], e.x[1] > 0.5, AgSvcSymbolOf((ulong)e.x[0], e.x[1] > 0.5));
      case AG_TG_S7:
         return AgSvcTextS7(c, (ulong)e.x[0], AgSvcSymbolOf((ulong)e.x[0], false), (long)e.x[1]);
      case AG_TG_S8:
         if((int)e.x[0] == 1)
            return AgSvcTextS8Released(c, (datetime)(long)e.x[1], e.x[2]);
         return AgSvcTextS8Again(c, (datetime)(long)e.x[1]);
      case AG_TG_S9:
         return AgSvcTextS9(c, (long)e.x[0], e.x[3]);
      case AG_TG_S10:
         return AgSvcTextS10(c, (datetime)(long)e.x[0], (datetime)(long)e.x[1], (long)e.x[2]);
      case AG_TG_S12:
         if((int)e.x[0] == 1)
            return AgSvcTextS12Blocked(c, (int)e.x[1]);
         return AgSvcTextS12Restored(c);
      case AG_TG_S15:
         return AgSvcTextS15(c);
      case AG_TG_S16:
         return AgSvcTextS16(c, (datetime)(long)e.x[1], (int)e.x[0], (int)e.x[2], (long)e.x[4], (long)e.x[5], -1);
      case AG_TG_S17:
         return AgSvcTextS17(c, (int)e.x[0], (int)e.x[1]);
      case AG_TG_S18:
         return AgSvcTextS18(c, (long)e.x[0]);
      case AG_TG_S19:
         if((int)e.x[0] == 1)
            return AgSvcTextS19Locked(c, (int)e.x[4], e.x[1], e.x[3], e.x[2], AgSvcCurrency());
         return AgSvcTextS19Raise(c, e.x[1], e.x[2]);
      case AG_TG_S20:
         return AgSvcTextS20(c, (long)e.x[2]);
      case AG_TG_S21:
         return AgSvcTextS21(c);
      case AG_TG_S22:
         return AgSvcTextS22(c, (long)e.x[0], (int)e.x[1]);
      case AG_TG_S24:
         return AgSvcTextS24(c);
      case AG_TG_S25:
         return AgSvcTextS25(c, (int)e.x[0], (datetime)(long)e.x[1], (datetime)(long)e.x[2], (int)e.x[3]);
     }
   return "";
  }

//--- a stop in place: recompile, chart change, inputs, account, template
bool AgSvcInPlace(const AgTgEvent &e)
  {
   if(e.code != AG_TG_S2)
      return false;
   int r = (int)e.x[0];
   return r == 2 || r == 3 || r == 5 || r == 6 || r == 7;
  }

//--- one event to a waiting message, or suppressed, or merged
void AgSvcConvertOne(const AgTgEvent &e, const datetime now, const long not_kept)
  {
   //--- ML-35 (1): a stop for a chart timeframe or symbol change, reason 3,
   //--- is acknowledged and sends nothing; this build's EA queues none, a
   //--- queue an earlier build wrote may hold one
   if(e.code == AG_TG_S2 && AgTgSilentReason((int)e.x[0]))
     {
      AgSvcAdvance(e.seq);
      return;
     }
   string cls = AgTgCodeText(e.code);
   string key = AgSvcDedupKey(e);
   if(key != "" && AgSvcSuppressed(cls, key, now))
     {
      AgSvcAdvance(e.seq);
      return;
     }
   if(e.code == AG_TG_S4 || e.code == AG_TG_S16 || e.code == AG_TG_S5)
     {
      ArrayResize(g_svc_lock_times, g_svc_lock_count + 1);
      g_svc_lock_times[g_svc_lock_count] = e.server_t;
      g_svc_lock_count++;
     }
   AgSvcEnqueue(AgSvcRender(e), cls, e.seq, e.seq, e.local_t, not_kept, AgSvcTakeHeld(cls), (int)e.x[0]);
  }

//--- the held stop and the start that follows it, one restarted message
void AgSvcMerge(const AgTgEvent &stop, const AgTgEvent &start)
  {
   //--- ML-35 (1): a reason 3 stop merges into nothing; the stop and its
   //--- start are both acknowledged without a message, and no lock is counted
   if(AgTgSilentReason((int)stop.x[0]))
     {
      AgSvcAdvance(stop.seq);
      AgSvcConsume(start.seq);
      return;
     }
   AgTgCommon c;
   AgSvcCommonFromEvent(start, c);
   string text;
   string cls;
   if(start.code == AG_TG_S1)
     {
      text = AgSvcTextS1Restarted(c, (int)stop.x[0]);
      cls  = "S2+S1";
     }
   else
     {
      text = AgSvcTextS16(c, (datetime)(long)start.x[1], (int)start.x[0], (int)start.x[2],
                         (long)start.x[4], (long)start.x[5], (int)stop.x[0]);
      cls  = "S2+S16";
      ArrayResize(g_svc_lock_times, g_svc_lock_count + 1);
      g_svc_lock_times[g_svc_lock_count] = start.server_t;
      g_svc_lock_count++;
     }
   AgSvcEnqueue(text, cls, stop.seq, stop.seq, start.local_t, 0, 0);
   AgSvcConsume(start.seq);
  }

//+------------------------------------------------------------------+
//| THE CONVERSION OF NEW EVENTS, strictly in seq order (1.9). An    |
//| in place stop is held up to 60 s, and the events behind it with  |
//| it, for a start to merge with; a refusal ends the hold at once.  |
//+------------------------------------------------------------------+
void AgSvcConvert(const datetime now)
  {
   for(int i = 0; i < g_svc_event_count; i++)
     {
      AgTgEvent e = g_svc_events[i];
      if(e.seq <= g_svc_enq_upto)
         continue;
      if(AgSvcConsumed(e.seq))
        {
         AgSvcAdvance(e.seq);
         g_svc_enq_upto = e.seq;
         continue;
        }
      long not_kept = (g_svc_enq_upto > 0 && e.seq > g_svc_enq_upto + 1) ? e.seq - g_svc_enq_upto - 1 : 0;
      if(AgSvcInPlace(e))
        {
         int start_at = -1;
         for(int j = i + 1; j < g_svc_event_count; j++)
            if(g_svc_events[j].code == AG_TG_S1 || g_svc_events[j].code == AG_TG_S16)
              {
               start_at = j;
               break;
              }
         if(start_at >= 0)
           {
            AgSvcMerge(e, g_svc_events[start_at]);
            g_svc_hold     = false;
            g_svc_enq_upto = e.seq;
            continue;
           }
         if(now < e.local_t + AG_SVC_HOLD_SECONDS && !g_svc_refusal_new)
           {
            g_svc_hold       = true;
            g_svc_hold_seq   = e.seq;
            g_svc_hold_until = e.local_t + AG_SVC_HOLD_SECONDS;
            return;   // held, and every event behind it with it
           }
         g_svc_hold = false;   // the hold ends: the stop goes alone, item 4 applies from here
        }
      AgSvcConvertOne(e, now, not_kept);
      g_svc_enq_upto = e.seq;
     }
  }

//+------------------------------------------------------------------+
//| THE QUEUE READ (1.4): read only, the whole file, acted on only   |
//| when it parses and its checksum verifies (1.7).                  |
//+------------------------------------------------------------------+
void AgSvcSummary(const long old_anchor, const long new_anchor, const double old_peak)
  {
   bool     ok_old = true, ok_new = true;
   double   run_min = 0.0, run_max = 0.0;
   ulong    max_ticket = 0;
   datetime max_time = 0;
   double from_old = AgRealizedRunFold((datetime)old_anchor, ok_old, run_min, run_max, max_ticket, max_time);
   double from_new = AgRealizedRunFold((datetime)new_anchor, ok_new, run_min, run_max, max_ticket, max_time);
   if(!ok_old || !ok_new)
     {
      AgWarn("alerts summary not sent: the history read failed");
      return;
     }
   long locks = 0;
   for(int i = 0; i < g_svc_lock_count; i++)
      if(g_svc_lock_times[i] >= old_anchor && g_svc_lock_times[i] < new_anchor)
         locks++;
   AgTgCommon c;
   AgSvcCommonNow(c, true);
   AgSvcEnqueue(AgSvcTextS14(c, (datetime)old_anchor, from_old - from_new, old_peak, locks,
                            g_svc_snap.enforced_limit),
                "S14", 0, 0, (long)TimeLocal(), 0, 0);
  }

void AgSvcReadQueue()
  {
   string text = "";
   if(!AgTgQueueReadText(AgTgQueuePath(g_svc_login), text))
      return;
   long         login = 0, next_seq = 0, latch = 0;
   int          mask = 0, count = 0;
   AgTgSnapshot snap;
   string       build = "", why = "";
   AgTgEvent    events[];
   if(!AgTgQueueParse(text, login, next_seq, latch, mask, snap, build, events, count, why))
      return;   // a read not taken, retried on the next loop
   if(login != g_svc_login)
      return;
   //--- the numbering went back: the file and the acknowledgement were both
   //--- lost, and every event the file holds is new (1.6)
   if(next_seq - 1 < g_svc_ack)
     {
      g_svc_ack      = 0;
      g_svc_enq_upto = 0;
     }
   g_svc_snap       = snap;
   g_svc_snap_build = build;
   g_svc_have_snap  = true;
   g_svc_event_count = 0;
   ArrayResize(g_svc_events, 0);
   for(int i = 0; i < count; i++)
     {
      if(events[i].code == AG_TG_S2 && events[i].local_t > g_svc_last_s2_local)
         g_svc_last_s2_local = events[i].local_t;
      if(events[i].seq <= g_svc_ack)
         continue;
      ArrayResize(g_svc_events, g_svc_event_count + 1);
      g_svc_events[g_svc_event_count] = events[i];
      g_svc_event_count++;
     }
   //--- S14 (TG-4 (B)): the snapshot's anchor advanced by exactly one day; the
   //--- EA's own anchors, so no second day boundary exists; more than a day is
   //--- S20 and no summary
   long a = snap.anchor;
   if(a > 0)
     {
      if(g_svc_s14_anchor == 0 || a == g_svc_s14_anchor)
         g_svc_s14_peak = snap.peak;
      else if(a == g_svc_s14_anchor + 86400)
        {
         AgSvcSummary(g_svc_s14_anchor, a, g_svc_s14_peak);
         g_svc_s14_peak = snap.peak;
        }
      else if(a > g_svc_s14_anchor)
         g_svc_s14_peak = snap.peak;
      if(a > g_svc_s14_anchor)
         g_svc_s14_anchor = a;
     }
  }

//+------------------------------------------------------------------+
//| THE GUARDIAN'S LIVENESS (item 4), read before the queue and      |
//| acted on after it, so a released mutex heartbeat is judged with  |
//| the stop event OnDeinit wrote before the release.                |
//+------------------------------------------------------------------+
int AgSvcReadLive(double &hb, double &id, const datetime now)
  {
   hb = 0.0;
   id = 0.0;
   GlobalVariableGet(AgGvInstance(), id);
   if(!GlobalVariableGet(AgGvHeartbeat(), hb))
      return AG_SVC_LIVE_MISSING;
   if(hb <= 0.5)
      return AG_SVC_LIVE_RELEASED;
   if((double)now - hb < AG_MUTEX_STALE_SECONDS)
      return AG_SVC_LIVE_FRESH;
   return AG_SVC_LIVE_STALE;
  }

void AgSvcLiveness(const int live, const double hb, const double id, const datetime now)
  {
   if(live != g_svc_live)
     {
      int prev = g_svc_live;
      int age  = (live == AG_SVC_LIVE_STALE) ? (int)((double)now - hb) : 0;
      AgInfo(AgTgGuardianLine(AgSvcLiveName(live), age));
      if(prev == AG_SVC_LIVE_FRESH && g_svc_ping_on)
         AgInfo(AgTgPingSkippedLine(AgSvcLiveName(live), age));
      if(live == AG_SVC_LIVE_FRESH)
        {
         //--- fresh again with the same instance after the episode's alert:
         //--- it responds again; a new instance is a new start, which the
         //--- queue reports as S1 or S16 instead
         if(prev == AG_SVC_LIVE_STALE && g_svc_alerted && id == g_svc_live_id)
           {
            AgTgCommon c;
            AgSvcCommonNow(c, true);
            if(!AgSvcSuppressed("LIVE_BACK", "LIVE_BACK", now))
               AgSvcEnqueue(AgSvcTextRespondsAgain(c, (long)(now - g_svc_live_since)), "LIVE_BACK",
                            0, 0, (long)now, 0, AgSvcTakeHeld("LIVE_BACK"));
           }
         g_svc_alerted = false;
        }
      else
         g_svc_live_id = id;
      g_svc_live       = live;
      g_svc_live_since = now;
     }
   if(live == AG_SVC_LIVE_FRESH)
     {
      g_svc_seen_fresh    = true;
      g_svc_last_fresh_hb = hb;
      return;
     }
   //--- AMENDMENT 2 of 2026-10-21: while an in place stop is held for the
   //--- restart merge, a released mutex heartbeat raises no alert here; when
   //--- the hold ends with no start, this applies from that moment
   if(g_svc_alerted || g_svc_hold)
      return;
   AgTgCommon c;
   AgSvcCommonNow(c, false);
   if(!g_svc_seen_fresh)
     {
      //--- the terminal's start races the guardian's init: wait from the
      //--- service's own start before saying it does not run
      if(now - g_svc_started >= AG_SVC_START_GRACE)
        {
         g_svc_alerted = true;
         AgSvcEnqueue(AgSvcTextNotRunning(c, (long)(now - g_svc_started)), "LIVE_NONE", 0, 0, (long)now, 0, 0);
        }
      return;
     }
   if(live == AG_SVC_LIVE_RELEASED)
     {
      //--- a release with its stop event on disk is a stop, which S2 reports;
      //--- the stop event's local time is at or after the last refresh
      bool has_stop = (g_svc_last_s2_local > 0 && (double)g_svc_last_s2_local >= g_svc_last_fresh_hb - 1.0);
      if(has_stop || now - g_svc_live_since < AG_SVC_RELEASE_GRACE)
         return;
      g_svc_alerted = true;
      AgSvcEnqueue(AgSvcTextNotResponding(c, (long)((double)now - g_svc_last_fresh_hb), true, g_svc_ping_on),
                   "LIVE_STOP", 0, 0, (long)now, 0, 0);
      return;
     }
   //--- stale or missing after it ran: at once
   g_svc_alerted = true;
   double since = (live == AG_SVC_LIVE_STALE) ? hb : g_svc_last_fresh_hb;
   AgSvcEnqueue(AgSvcTextNotResponding(c, (long)((double)now - since), false, g_svc_ping_on),
                "LIVE_STOP", 0, 0, (long)now, 0, 0);
  }

//+------------------------------------------------------------------+
//| A REFUSED START (1.10): one GV the refused instance sets, read   |
//| here, reported once; the service alone writes the seen value.    |
//+------------------------------------------------------------------+
void AgSvcReadRefusal()
  {
   g_svc_refusal_new = false;
   double v = 0.0;
   if(!GlobalVariableGet(AgGvTgRefused(g_svc_login), v))
      return;
   double seen = 0.0;
   GlobalVariableGet(AgGvTgRefSeen(g_svc_login), seen);
   if(v <= seen + 0.5)
      return;
   long raw = (long)MathRound(v);
   g_svc_refusal_new   = true;
   g_svc_refusal_code  = (int)(raw % 100);
   g_svc_refusal_local = raw / 100;
   GlobalVariableSet(AgGvTgRefSeen(g_svc_login), v);
   GlobalVariablesFlush();
  }

void AgSvcReportRefusal()
  {
   if(!g_svc_refusal_new)
      return;
   g_svc_refusal_new = false;
   AgTgCommon c;
   if(g_svc_refusal_code == 3)
     {
      //--- the live instance runs on: its state, the day's result not computed
      AgSvcCommonNow(c, g_svc_live == AG_SVC_LIVE_FRESH);
      c.pnl_mode = AG_TG_PNL_NONE;
      AgSvcEnqueue(AgSvcTextS3Second(c), "S3", 0, 0, g_svc_refusal_local, 0, 0);
      return;
     }
   AgSvcCommonNow(c, false);
   AgSvcEnqueue(AgSvcTextS3Refused(c), "S3", 0, 0, g_svc_refusal_local, 0, 0);
  }

//+------------------------------------------------------------------+
//| THE PERIODIC STATUS (item 6), also the command's reply           |
//+------------------------------------------------------------------+
string AgSvcStatusText(const datetime now)
  {
   double hb = 0.0, id = 0.0;
   int    live = AgSvcReadLive(hb, id, now);
   bool   runs = (live == AG_SVC_LIVE_FRESH);
   AgTgCommon c;
   AgSvcCommonNow(c, runs);
   long hb_age   = -1;
   long data_age = -1;
   if(runs)
     {
      hb_age = (long)((double)now - hb);
      if(g_svc_have_snap && now - (datetime)g_svc_snap.local_t > AG_SVC_DATA_OLD)
         data_age = (long)(now - (datetime)g_svc_snap.local_t);
     }
   else if(live == AG_SVC_LIVE_STALE)
      hb_age = (long)((double)now - hb);
   return AgSvcTextStatus(c, hb_age, data_age, g_svc_have_snap ? (datetime)g_svc_snap.locked_until : 0);
  }

//--- TG-15 (A): the local clock's 4 hour slots; a slot missed while the
//--- service did not run is not sent late. On this personal edition (PTL-4,
//--- PTL-5 Q21 (C), Q22 (B)) the 08:00 slot sends the status in every state,
//--- the other slots only while the account is not protected; sent without
//--- sound while protected (Q23 (B))
void AgSvcStatusSlot(const datetime now)
  {
   long slot = AgTgStatusSlot((long)now);
   if(g_svc_last_slot == 0)
     {
      g_svc_last_slot = slot;
      return;
     }
   if(slot == g_svc_last_slot)
      return;
   g_svc_last_slot = slot;
   if(AgTgStatusDue(slot, AgSvcProtected(), AG_SVC_STATUS_DAILY_HOUR))
      AgSvcEnqueue(AgSvcStatusText(now), "STATUS", 0, 0, (long)now, 0, 0);
  }

//+------------------------------------------------------------------+
//| THE NETWORK. One request per loop at most, every one with the    |
//| timeout constant; the guardian waits on none of them.            |
//+------------------------------------------------------------------+
int AgSvcRequest(const string method, const string url, const string headers, const string body,
                 const int timeout_ms, string &answer, int &err, int &ms)
  {
   char data[];
   char result[];
   string result_headers = "";
   if(body != "")
      AgTgUtf8Bytes(body, data);
   ResetLastError();
   uint t0 = GetTickCount();
   int code = WebRequest(method, url, headers, timeout_ms, data, result, result_headers);
   ms  = (int)(GetTickCount() - t0);
   err = (code == -1) ? GetLastError() : 0;
   answer = AgTgUtf8ToString(result, ArraySize(result));
   return code;
  }

//--- one sendMessage body: F10's HTML form, the text escaped and its headline
//--- bold, or the plain text as rendered; a silent message carries
//--- disable_notification in both forms alike (Q23 (B))
string AgSvcSendBody(const string text, const bool html, const bool silent)
  {
   return "{\"chat_id\":\"" + TelegramChatId + "\",\"text\":\"" + AgJsonEscape(html ? AgTgHtmlBold(text) : text)
        + "\"" + (html ? ",\"parse_mode\":\"HTML\"" : "") + ",\"disable_web_page_preview\":true"
        + (silent ? ",\"disable_notification\":true" : "") + "}";
  }

//--- one sendMessage, the HTML form first (F10); a 400 to it has the plain
//--- text sent once more at once, the 400 journaled and the second request's
//--- line carrying the class with " plain". plain_retry false makes it one
//--- attempt only. True when Telegram took the message.
bool AgSvcSendText(const string text, const long seq, const string cls, const int timeout_ms, const datetime now,
                   const bool plain_retry = true, const bool silent = false)
  {
   string url  = "https://api.telegram.org/bot" + TelegramToken + "/sendMessage";
   string head = "Content-Type: application/json; charset=utf-8\r\n";
   string line_cls = cls;
   string answer = "";
   int    err = 0, ms = 0;
   int    http = AgSvcRequest("POST", url, head, AgSvcSendBody(text, true, silent), timeout_ms, answer, err, ms);
   if(plain_retry && AgTgPlainAfter(http, true))
     {
      AgInfo(AgTgFailedLine(seq, cls, http, err, ms));
      line_cls = cls + " plain";
      http = AgSvcRequest("POST", url, head, AgSvcSendBody(text, false, silent), timeout_ms, answer, err, ms);
     }
   g_svc_next_send = now + AG_SVC_SEND_GAP;
   if(http == 200)
     {
      AgInfo(AgTgSentLine(seq, line_cls, http, ms));
      g_svc_fail_count    = 0;
      g_svc_backoff_until = 0;
      return true;
     }
   AgInfo(AgTgFailedLine(seq, line_cls, http, err, ms));
   if(http == 429)
      g_svc_retry_until = now + AgTgRetryAfter(answer) + 1;
   if(g_svc_fail_since == 0)
      g_svc_fail_since = now;
   g_svc_fail_count++;
   int wait = 1;
   for(int i = 0; i < g_svc_fail_count && wait < AG_SVC_BACKOFF_MAX; i++)
      wait *= 2;
   g_svc_backoff_until = now + MathMin(wait, AG_SVC_BACKOFF_MAX);
   return false;
  }

//--- the oldest waiting message, with its closing lines rendered now and the
//--- build line where its class carries one (F9)
bool AgSvcSendFirst(const datetime now, const int timeout_ms)
  {
   long delay = (long)now - g_out_local[0];
   string text = AgSvcFinish(g_out_text[0], g_out_notkept[0], g_out_heldback[0],
                            delay > AG_SVC_DELAY_SECONDS ? delay : 0, AgSvcBuildLineOf(g_out_cls[0]));
   if(!AgSvcSendText(text, g_out_seq[0], g_out_cls[0], timeout_ms, now, true, g_out_silent[0]))
      return false;
   if(g_out_ack[0] > 0)
      AgSvcAck(g_out_ack[0]);
   AgSvcDropFirst();
   return true;
  }

void AgSvcPing(const datetime now)
  {
   g_svc_last_ping = now;
   string answer = "";
   int    err = 0, ms = 0;
   int    http = AgSvcRequest("GET", NetworkHeartbeatUrl, "", "", AG_SVC_TIMEOUT_MS, answer, err, ms);
   if(http != 200)
      AgInfo(AgTgFailedLine(0, "ping", http, err, ms));
   else if(g_svc_last_ping_log == 0 || now - g_svc_last_ping_log >= AG_SVC_PING_LOG_SECONDS)
     {
      AgInfo(AgTgPingLine(http, ms));
      g_svc_last_ping_log = now;
     }
  }

//+------------------------------------------------------------------+
//| THE TELEGRAM LOCK, the service's side (PTL-1, PTL-5, PTL-6; plan |
//| docs/PLAN_PERSONAL_TELEGRAM_LOCK_2026-11-22.md sections 3 to 6,  |
//| 16 and 17). A lock text brings one card; its buttons choose,     |
//| review and press Lock; the press writes one request number the   |
//| guardian takes like a click of its own panel, and the guardian's |
//| result number comes back. Every request keeps the timeout        |
//| constant and goes out one per loop, before the other network     |
//| work while a card is open (section 4).                           |
//+------------------------------------------------------------------+
//--- the configured chat, compared as text; the value is never journaled
bool AgSvcFromChat(const string chat_id) { return chat_id != "" && chat_id == TelegramChatId; }

bool AgSvcChatPrivate() { return AgTgChatIsPrivate(TelegramChatId); }

bool AgSvcCardOpen() { return g_svc_card_id > 0; }

//--- the poll's interval now (section 4)
int AgSvcPollInterval()
  {
   return AgTgPollInterval(AgSvcCardOpen(), g_svc_poll_fails, AG_SVC_POLL_SECONDS, AG_SVC_CARD_POLL_SECONDS,
                           AG_SVC_BACKOFF_MAX, AG_SVC_CARD_BACKOFF_MAX);
  }

//--- one request of the card waiting for the network
void AgSvcOpAdd(const int kind, const string text, const string ref, const string keys, const int card)
  {
   ArrayResize(g_op_kind, g_op_count + 1);
   ArrayResize(g_op_text, g_op_count + 1);
   ArrayResize(g_op_ref, g_op_count + 1);
   ArrayResize(g_op_keys, g_op_count + 1);
   ArrayResize(g_op_card, g_op_count + 1);
   g_op_kind[g_op_count] = kind;
   g_op_text[g_op_count] = text;
   g_op_ref[g_op_count]  = ref;
   g_op_keys[g_op_count] = keys;
   g_op_card[g_op_count] = card;
   g_op_count++;
  }

void AgSvcOpDropFirst()
  {
   for(int i = 1; i < g_op_count; i++)
     {
      g_op_kind[i - 1] = g_op_kind[i];
      g_op_text[i - 1] = g_op_text[i];
      g_op_ref[i - 1]  = g_op_ref[i];
      g_op_keys[i - 1] = g_op_keys[i];
      g_op_card[i - 1] = g_op_card[i];
     }
   g_op_count--;
   ArrayResize(g_op_kind, g_op_count);
   ArrayResize(g_op_text, g_op_count);
   ArrayResize(g_op_ref, g_op_count);
   ArrayResize(g_op_keys, g_op_count);
   ArrayResize(g_op_card, g_op_count);
  }

//--- the answer to a press goes first among the card's requests, after the
//--- answers already waiting; one attempt, and it never gates the lock
//--- (section 11, build facts)
void AgSvcOpAnswer(const string callback_id, const string text)
  {
   if(callback_id == "")
      return;
   AgSvcOpAdd(AG_SVC_OP_ANSWER, text, callback_id, "", 0);
   int at = 0;
   while(at < g_op_count - 1 && g_op_kind[at] == AG_SVC_OP_ANSWER)
      at++;
   for(int i = g_op_count - 1; i > at; i--)
     {
      g_op_kind[i] = g_op_kind[i - 1];
      g_op_text[i] = g_op_text[i - 1];
      g_op_ref[i]  = g_op_ref[i - 1];
      g_op_keys[i] = g_op_keys[i - 1];
      g_op_card[i] = g_op_card[i - 1];
     }
   g_op_kind[at] = AG_SVC_OP_ANSWER;
   g_op_text[at] = text;
   g_op_ref[at]  = callback_id;
   g_op_keys[at] = "";
   g_op_card[at] = 0;
  }

//--- the requests of a card not sent yet go with it; the answers stay
void AgSvcOpDropCard(const int card)
  {
   int keep = 0;
   for(int i = 0; i < g_op_count; i++)
     {
      if(g_op_kind[i] != AG_SVC_OP_ANSWER && g_op_card[i] == card)
         continue;
      g_op_kind[keep] = g_op_kind[i];
      g_op_text[keep] = g_op_text[i];
      g_op_ref[keep]  = g_op_ref[i];
      g_op_keys[keep] = g_op_keys[i];
      g_op_card[keep] = g_op_card[i];
      keep++;
     }
   g_op_count = keep;
   ArrayResize(g_op_kind, g_op_count);
   ArrayResize(g_op_text, g_op_count);
   ArrayResize(g_op_ref, g_op_count);
   ArrayResize(g_op_keys, g_op_count);
   ArrayResize(g_op_card, g_op_count);
  }

void AgSvcOpClear()
  {
   g_op_count = 0;
   ArrayResize(g_op_kind, 0);
   ArrayResize(g_op_text, 0);
   ArrayResize(g_op_ref, 0);
   ArrayResize(g_op_keys, 0);
   ArrayResize(g_op_card, 0);
  }

//--- the keyboards of the card (L14): the four choices in two rows; the review
//--- with Back; armed, Lock added on a row of its own below Back, so a finger
//--- aimed at Back never meets Lock where Back was (ML-40); none once sent
string AgSvcLockButton(const string action)
  {
   return AgTgInlineButton(AgSvcLockTextButton(action), AgTgLockCallbackData(g_svc_session, g_svc_card_id, action));
  }

string AgSvcLockKeys(const int stage)
  {
   if(stage == AG_TGLOCK_STAGE_CHOOSE)
      return "{\"inline_keyboard\":[[" + AgSvcLockButton("15") + "," + AgSvcLockButton("30") + "],["
             + AgSvcLockButton("60") + "," + AgSvcLockButton("EOD") + "]]}";
   if(stage == AG_TGLOCK_STAGE_REVIEW)
      return "{\"inline_keyboard\":[[" + AgSvcLockButton("BACK") + "]]}";
   if(stage == AG_TGLOCK_STAGE_ARMED)
      return "{\"inline_keyboard\":[[" + AgSvcLockButton("BACK") + "],[" + AgSvcLockButton("LOCK") + "]]}";
   return "{\"inline_keyboard\":[]}";
  }

//--- the common lines of a card's text (Q18 (A)): the guardian's figures when it runs
void AgSvcLockCommon(AgTgCommon &c) { AgSvcCommonNow(c, g_svc_live == AG_SVC_LIVE_FRESH && g_svc_have_snap); }

//--- the server clock frozen: it has not moved for AG_SVC_FROZEN_SECONDS (L13)
bool AgSvcServerFrozen() { return GetTickCount64() - g_svc_server_moved >= (ulong)AG_SVC_FROZEN_SECONDS * 1000; }

//--- the review of the open card (L2, L3) with the notes of L13 that apply,
//--- Lock shown when armed; its end is the one the review showed at its opening
string AgSvcLockReviewText(const bool armed)
  {
   AgTgCommon c;
   AgSvcLockCommon(c);
   datetime until = (g_svc_have_snap && g_svc_snap.state == AG_STATE_LOCKED) ? (datetime)g_svc_snap.locked_until : 0;
   return AgSvcLockTextReview(c, g_svc_card_form, g_svc_card_length, g_svc_card_end, g_svc_card_local_end,
                              PositionsTotal(), OrdersTotal(), AgSvcServerFrozen(), until, armed);
  }

//--- an edit of the open card: its text and the keyboard of the stage given
void AgSvcCardEdit(const string text, const int stage)
  {
   AgSvcOpAdd(AG_SVC_OP_EDIT, text, "", AgSvcLockKeys(stage), g_svc_card_id);
  }

//--- a card ends by time or by its verdict, its last edit already waiting
void AgSvcCardEnd()
  {
   g_svc_card_id    = 0;
   g_svc_card_stage = AG_TGLOCK_STAGE_NONE;
  }

//--- every open card closes at a new command, a login change and a restart
//--- (3.2 steps 3 and 10); its requests not sent yet go with it
void AgSvcCardClose()
  {
   if(g_svc_card_id > 0)
      AgSvcOpDropCard(g_svc_card_id);
   AgSvcCardEnd();
  }

//--- a new card (3.2 step 3): the next number of this session, the four
//--- choices, sent as a new message without sound (Q23 (B))
void AgSvcCardStart(const datetime now)
  {
   g_svc_card_next   = (g_svc_card_next >= AG_TGLOCK_CARD_MAX) ? 1 : g_svc_card_next + 1;
   g_svc_card_id     = g_svc_card_next;
   g_svc_card_stage  = AG_TGLOCK_STAGE_CHOOSE;
   g_svc_card_opened = GetTickCount64();
   g_svc_card_used   = "|";
   AgInfo(AgTgLockCardLine(g_svc_card_id));
   AgTgCommon c;
   AgSvcLockCommon(c);
   AgSvcOpAdd(AG_SVC_OP_CARD, AgSvcLockTextCard(c), "", AgSvcLockKeys(AG_TGLOCK_STAGE_CHOOSE), g_svc_card_id);
  }

//--- a choice (3.2 step 4): the review of it, with the end it would take at
//--- the server clock of now, "about" for a duration (Q2 (A)), and the same end
//--- on the computer's clock; P is the minutes, or the day number of the anchor
//--- the review shows (16.1)
void AgSvcCardChoose(const string action)
  {
   datetime server = TimeCurrent();
   datetime local  = TimeLocal();
   if(action == "EOD")
     {
      g_svc_card_form = AG_TGLOCK_FORM_END_OF_DAY;
      g_svc_card_end  = AgNextDayAnchor(server);
      g_svc_card_p    = AgTgLockDayNumber(server);
     }
   else
     {
      g_svc_card_form = AG_TGLOCK_FORM_DURATION;
      g_svc_card_p    = (int)StringToInteger(action);
      g_svc_card_end  = (datetime)((long)server + (long)g_svc_card_p * 60);
     }
   g_svc_card_length    = (long)g_svc_card_end - (long)server;
   g_svc_card_local_end = (datetime)((long)local + g_svc_card_length);
   g_svc_card_review    = GetTickCount64();
   g_svc_card_stage     = AG_TGLOCK_STAGE_REVIEW;
   AgInfo(AgTgLockChoiceLine(g_svc_card_id, g_svc_card_form, g_svc_card_p));
   AgSvcCardEdit(AgSvcLockReviewText(false), AG_TGLOCK_STAGE_REVIEW);
  }

//--- Lock (3.2 step 6): THE ONE WRITE of the request, at one site and with no
//--- flush (PTL-5 Q1 (A)); the request is followed from here to its verdict,
//--- the guardian's answer awaited for 20 s
void AgSvcCardLock()
  {
   long t = (long)TimeLocal();
   long v = AgTgLockPack(t, g_svc_card_form, g_svc_card_p);
   GlobalVariableSet(AgGvTgLockReq(g_svc_login), (double)v);
   datetime server      = TimeCurrent();
   g_svc_req_stamp      = t;
   g_svc_req_card       = g_svc_card_id;
   g_svc_req_msg        = (g_svc_msg_card == g_svc_card_id) ? g_svc_msg_id : 0;
   g_svc_req_sent       = GetTickCount64();
   g_svc_req_code       = 0;
   g_svc_req_prev_until = g_svc_have_snap ? (datetime)g_svc_snap.locked_until : 0;
   g_svc_req_est_end    = (g_svc_card_form == AG_TGLOCK_FORM_END_OF_DAY) ? AgNextDayAnchor(server)
                                                                         : (datetime)((long)server + (long)g_svc_card_p * 60);
   g_svc_card_stage     = AG_TGLOCK_STAGE_WAIT;
   AgInfo(AgTgLockRequestLine(g_svc_card_id, t, v));
  }

//--- the verdict edit of the request's own card, sent to that card's message
//--- even when a newer card has opened meanwhile; no keyboard any more
void AgSvcRequestEdit(const string text)
  {
   long msg = g_svc_req_msg;
   if(msg <= 0 && g_svc_msg_card == g_svc_req_card)
      msg = g_svc_msg_id;
   if(msg > 0)
      AgSvcOpAdd(AG_SVC_OP_EDIT, text, (string)msg, AgSvcLockKeys(AG_TGLOCK_STAGE_CLOSED), 0);
  }

//--- the request's verdict is out: its card ends with it when still open
void AgSvcRequestEnd()
  {
   if(g_svc_card_id > 0 && g_svc_card_id == g_svc_req_card)
      AgSvcCardEnd();
   g_svc_req_stamp = 0;
   g_svc_req_card  = 0;
   g_svc_req_msg   = 0;
   g_svc_req_code  = 0;
  }

//--- once a loop while a request is in flight (3.2 step 9): the guardian's
//--- result for its own stamp only; a lock or an extension waits up to
//--- AG_SVC_VERDICT_WAIT_MS for the guardian's figures to show its end, then
//--- names the end the request asked for; a refusal, and no answer within
//--- 20 s, are an edit and a new message with sound (Q14 (A))
void AgSvcRequestTick(const ulong tick, const datetime now)
  {
   if(g_svc_req_stamp == 0)
      return;
   AgTgCommon c;
   if(g_svc_req_code == 0)
     {
      double r    = 0.0;
      long   t    = 0;
      int    code = 0;
      if(GlobalVariableGet(AgGvTgLockRes(g_svc_login), r) && AgTgLockResUnpack(r, t, code) && t == g_svc_req_stamp)
        {
         g_svc_req_code    = code;
         g_svc_req_code_at = tick;
         AgInfo(AgTgLockResultLine(g_svc_req_card, code, (long)(tick - g_svc_req_sent)));
        }
      else
        {
         if(AgTgCardStageAt(AG_TGLOCK_STAGE_WAIT, 0, 0, g_svc_req_sent, tick, (ulong)AG_SVC_CARD_SECONDS * 1000,
                            (ulong)AG_SVC_REVIEW_SECONDS * 1000, (ulong)AG_SVC_ARM_SECONDS * 1000,
                            (ulong)AG_SVC_RESULT_SECONDS * 1000) != AG_TGLOCK_STAGE_CLOSED)
            return;
         AgInfo(AgTgLockNoAnswerLine(g_svc_req_card));
         AgSvcLockCommon(c);
         string text = AgSvcLockTextNoAnswer(c);
         AgSvcRequestEdit(text);
         AgSvcEnqueue(text, "LOCK_NO_ANSWER", 0, 0, (long)now, 0, 0);
         AgSvcRequestEnd();
         return;
        }
     }
   AgSvcLockCommon(c);
   if(g_svc_req_code == AG_TGLOCK_RES_ENGAGED || g_svc_req_code == AG_TGLOCK_RES_EXTENDED)
     {
      bool shown = g_svc_have_snap && g_svc_snap.state == AG_STATE_LOCKED
                   && (datetime)g_svc_snap.locked_until > g_svc_req_prev_until;
      if(!shown && tick - g_svc_req_code_at < AG_SVC_VERDICT_WAIT_MS)
         return;
      datetime end = shown ? (datetime)g_svc_snap.locked_until : g_svc_req_est_end;
      AgSvcRequestEdit((g_svc_req_code == AG_TGLOCK_RES_ENGAGED) ? AgSvcLockTextLocked(c, end) : AgSvcLockTextExtended(c, end));
      AgSvcRequestEnd();
      return;
     }
   string text = AgSvcLockTextRefused(c, g_svc_req_code);
   AgSvcRequestEdit(text);
   AgSvcEnqueue(text, "LOCK_REFUSED", 0, 0, (long)now, 0, 0);
   AgSvcRequestEnd();
  }

//--- once a loop: the server clock's movement, the request in flight, and the
//--- card's timers (16.4); a card that waits for its request's verdict is the
//--- request's to close
void AgSvcCardTick(const datetime now)
  {
   datetime server = TimeCurrent();
   if(server != g_svc_server_seen)
     {
      g_svc_server_seen  = server;
      g_svc_server_moved = GetTickCount64();
     }
   ulong tick = GetTickCount64();
   AgSvcRequestTick(tick, now);
   if(g_svc_card_id <= 0)
      return;
   if(g_svc_card_stage == AG_TGLOCK_STAGE_WAIT)
      return;
   int next = AgTgCardStageAt(g_svc_card_stage, g_svc_card_opened, g_svc_card_review, 0, tick,
                              (ulong)AG_SVC_CARD_SECONDS * 1000, (ulong)AG_SVC_REVIEW_SECONDS * 1000,
                              (ulong)AG_SVC_ARM_SECONDS * 1000, (ulong)AG_SVC_RESULT_SECONDS * 1000);
   if(next == g_svc_card_stage)
      return;
   if(next == AG_TGLOCK_STAGE_ARMED)
     {
      g_svc_card_stage = AG_TGLOCK_STAGE_ARMED;
      AgInfo(AgTgLockArmedLine(g_svc_card_id));
      AgSvcCardEdit(AgSvcLockReviewText(true), AG_TGLOCK_STAGE_ARMED);
      return;
     }
   //--- the choices' 120 s or a review's 60 s are over: the card reads timed out (L10)
   AgTgCommon c;
   AgSvcLockCommon(c);
   AgInfo(AgTgLockTimedOutLine(g_svc_card_id));
   AgSvcCardEdit(AgSvcLockTextTimedOut(c), AG_TGLOCK_STAGE_CLOSED);
   AgSvcCardEnd();
  }

//--- a lock text from the configured chat (3.2 steps 1 to 3): no card when
//--- the guardian cannot take it or the chat is not private, the reason
//--- answered instead (Q10 (A), Q12 (A)); else a new card, any open one closed
void AgSvcLockCommand(const datetime now)
  {
   bool fresh = (g_svc_live == AG_SVC_LIVE_FRESH && g_svc_have_snap);
   int  why   = AgTgLockOfferWhy(AgSvcChatPrivate(), fresh, g_svc_have_snap ? g_svc_snap.state : AG_TG_STATE_NOT_RUNNING);
   AgSvcCardClose();
   if(why != 0)
     {
      AgInfo(AgTgLockNotOfferedLine(why));
      AgTgCommon c;
      AgSvcCommonNow(c, fresh);
      AgSvcEnqueue(AgSvcLockTextNotAvailable(c, why), "LOCK_NA", 0, 0, (long)now, 0, 0);
      return;
     }
   AgSvcCardStart(now);
  }

//--- a press of an inline button (3.2 step 5): from the configured private
//--- chat only, its data naming this session and the open card
void AgSvcLockPress(const AgTgUpdate &u, const datetime now)
  {
   if(!AgSvcFromChat(u.chat_id) || !AgSvcFromChat(u.sender_id))
     {
      AgInfo(AgTgLockDroppedLine("chat"));   // not answered: the press is not the configured chat's
      return;
     }
   string action = "";
   string why    = "";
   if(!AgTgLockCallbackParse(u.data, g_svc_session, g_svc_card_id, action, why))
     {
      AgInfo(AgTgLockDroppedLine(why));
      AgSvcOpAnswer(u.callback_id, (why == "data") ? "" : AgSvcLockTextAnswer(AG_TGLOCK_ANSWER_CLOSED));
      if(why == "session" && !g_svc_late_sent)
        {
         //--- Q11 (B): a press of a card from before this start brings one
         //--- message with sound, once per start
         g_svc_late_sent = true;
         AgTgCommon c;
         AgSvcLockCommon(c);
         AgSvcEnqueue(AgSvcLockTextOldPress(c), "LOCK_OLD", 0, 0, (long)now, 0, 0);
        }
      return;
     }
   int verdict = AgTgCardPress(g_svc_card_stage, action, g_svc_card_used);
   if(verdict == AG_TGLOCK_PRESS_LOCK && g_svc_req_stamp != 0)
      verdict = AG_TGLOCK_PRESS_USED;   // one request in flight at a time: an earlier card's verdict is still awaited
   if(verdict == AG_TGLOCK_PRESS_USED)
     {
      AgInfo(AgTgLockDroppedLine("used"));
      AgSvcOpAnswer(u.callback_id, AgSvcLockTextAnswer(AG_TGLOCK_ANSWER_USED));
      return;
     }
   g_svc_card_used += action + "|";
   if(verdict == AG_TGLOCK_PRESS_CHOICE)
     {
      AgSvcOpAnswer(u.callback_id, "");
      AgSvcCardChoose(action);
      return;
     }
   AgTgCommon c;
   AgSvcLockCommon(c);
   if(verdict == AG_TGLOCK_PRESS_BACK)
     {
      g_svc_card_stage = AG_TGLOCK_STAGE_CHOOSE;
      AgSvcOpAnswer(u.callback_id, "");
      AgSvcCardEdit(AgSvcLockTextCard(c), AG_TGLOCK_STAGE_CHOOSE);
      return;
     }
   AgSvcCardLock();
   AgSvcOpAnswer(u.callback_id, AgSvcLockTextAnswer(AG_TGLOCK_ANSWER_SENT));
   AgSvcCardEdit(AgSvcLockTextSent(c), AG_TGLOCK_STAGE_WAIT);
  }

//--- the lock texts and the presses of one poll's answer, through the second
//--- reader, in their order: a lock text closes the open card at its own place,
//--- so a later press of that card in the same answer is a press of a closed
//--- card (3.2 steps 3 and 10); one new card at most per poll, after the loop.
//--- Returns how many updates this path took, so the inbound line counts only
//--- the others.
int AgSvcLockUpdates(const string answer, const datetime now)
  {
   AgTgUpdate ups[];
   long max_id = -1;
   bool ok     = false;
   int  n      = AgTgReadUpdates(answer, ups, max_id, ok);
   int  taken  = 0;
   bool lock   = false;
   long now_gmt = (long)TimeGMT();
   for(int i = 0; i < n; i++)
     {
      if(ups[i].kind == AG_TG_UPDATE_CALLBACK)
        {
         taken++;
         AgSvcLockPress(ups[i], now);
        }
      else if(ups[i].kind == AG_TG_UPDATE_MESSAGE && AgSvcFromChat(ups[i].chat_id)
              && AgTgIsCommandText(ups[i].text, g_svc_lock_texts, g_svc_lock_text_count)
              && AgTgCommandFresh(ups[i].date, now_gmt, AG_SVC_COMMAND_MAX_AGE))
        {
         taken++;
         AgSvcCardClose();
         lock = true;
        }
     }
   if(lock)
      AgSvcLockCommand(now);
   return taken;
  }

//--- section 4: both update types, at most 20 updates, every request with
//--- the timeout constant; a failed or an unparsed poll backs off
void AgSvcPoll(const datetime now)
  {
   g_svc_last_poll = now;
   string url = "https://api.telegram.org/bot" + TelegramToken + "/getUpdates?offset="
              + (string)g_svc_offset + "&timeout=0&limit=20&allowed_updates=%5B%22message%22%2C%22callback_query%22%5D";
   string answer = "";
   int    err = 0, ms = 0;
   int    http = AgSvcRequest("GET", url, "", "", AG_SVC_TIMEOUT_MS, answer, err, ms);
   if(http != 200)
     {
      //--- 409: a webhook on the bot or a second poller; clearing it is the
      //--- owner's act. Every failure backs the poll off, up to 300 s idle
      //--- and 10 s while a card is open.
      AgInfo(AgTgFailedLine(0, "poll", http, err, ms));
      g_svc_poll_fails++;
      return;
     }
   long max_id  = -1;
   int  ignored = 0;
   bool ok      = false;
   int  matched = AgTgMatchCommandAny(answer, g_svc_commands, g_svc_command_count, TelegramChatId, (long)TimeGMT(),
                                    AG_SVC_COMMAND_MAX_AGE, max_id, ignored, ok);
   if(!ok)
     {
      AgInfo(AgTgFailedLine(0, "poll", http, -1, ms));
      g_svc_poll_fails++;   // an answer that does not parse backs off the same way
      return;
     }
   g_svc_poll_fails = 0;
   if(max_id >= 0)
      g_svc_offset = max_id + 1;   // the next poll confirms everything returned
   ignored -= AgSvcLockUpdates(answer, now);
   if(matched + ignored > 0)
      AgInfo(AgTgInboundLine(matched, ignored));
   if(matched > 0)
      AgSvcEnqueue(AgSvcStatusText(now), "REPLY", 0, 0, (long)now, 0, 0);   // several commands, one reply
  }

//--- the body of the card's send (message_id 0) or of an edit: F10's HTML
//--- form with the headline bold, and the keyboard; the send without sound
//--- (Q23 (B)), an edit raising none of its own
string AgSvcLockBody(const string text, const string keys, const long message_id)
  {
   string body = "{\"chat_id\":\"" + TelegramChatId + "\"";
   if(message_id > 0)
      body += ",\"message_id\":" + (string)message_id;
   body += ",\"text\":\"" + AgJsonEscape(AgTgHtmlBold(text)) + "\",\"parse_mode\":\"HTML\"";
   if(message_id == 0)
      body += ",\"disable_web_page_preview\":true"
              + (AgTgSilent("LOCK_CARD", 0, false) ? ",\"disable_notification\":true" : "");
   return body + ",\"reply_markup\":" + keys + "}";
  }

//--- the first of the card's requests: an answer to a press, the card's send
//--- or an edit; one attempt each, every one with the timeout constant
void AgSvcDoOp(const datetime now)
  {
   int    kind = g_op_kind[0];
   string text = g_op_text[0];
   string ref  = g_op_ref[0];
   string keys = g_op_keys[0];
   int    card = g_op_card[0];
   AgSvcOpDropFirst();
   string head   = "Content-Type: application/json; charset=utf-8\r\n";
   string base   = "https://api.telegram.org/bot" + TelegramToken;
   string answer = "";
   int    err = 0, ms = 0;
   if(kind == AG_SVC_OP_ANSWER)
     {
      string body = "{\"callback_query_id\":\"" + AgJsonEscape(ref) + "\""
                  + (text == "" ? "" : ",\"text\":\"" + AgJsonEscape(text) + "\"") + "}";
      int http = AgSvcRequest("POST", base + "/answerCallbackQuery", head, body, AG_SVC_TIMEOUT_MS, answer, err, ms);
      if(http == 200)
         AgInfo(AgTgSentLine(0, "LOCK_ANSWER", http, ms));
      else
         AgInfo(AgTgFailedLine(0, "LOCK_ANSWER", http, err, ms));
      return;
     }
   if(kind == AG_SVC_OP_CARD)
     {
      int  http = AgSvcRequest("POST", base + "/sendMessage", head, AgSvcLockBody(text, keys, 0), AG_SVC_TIMEOUT_MS,
                               answer, err, ms);
      long id   = (http == 200) ? AgTgSentMessageId(answer) : 0;
      if(id > 0)
        {
         AgInfo(AgTgSentLine(0, "LOCK_CARD", http, ms));
         g_svc_msg_card = card;
         g_svc_msg_id   = id;
         return;
        }
      AgInfo(AgTgFailedLine(0, "LOCK_CARD", http, err, ms));
      if(card == g_svc_card_id)
         AgSvcCardClose();   // no message to edit: the card dies, a new lock text brings a new one
      return;
     }
   //--- an edit: of the message given, a verdict's, or of the card whose
   //--- message id is known
   long msg = (ref != "") ? StringToInteger(ref) : ((card == g_svc_msg_card) ? g_svc_msg_id : 0);
   if(msg <= 0)
      return;
   int http = AgSvcRequest("POST", base + "/editMessageText", head, AgSvcLockBody(text, keys, msg),
                           AG_SVC_TIMEOUT_MS, answer, err, ms);
   if(http == 200)
      AgInfo(AgTgSentLine(0, "LOCK_EDIT", http, ms));
   else
      AgInfo(AgTgFailedLine(0, "LOCK_EDIT", http, err, ms));
  }

void AgSvcNetwork(const datetime now)
  {
   //--- the Telegram lock (section 4): the card's requests first, an answer to
   //--- a press or an edit, then the fast poll while a card is open, then the
   //--- order below
   if(g_svc_tg_on && g_op_count > 0)
     {
      AgSvcDoOp(now);
      return;
     }
   if(g_svc_cmd_on && AgSvcCardOpen() && now - g_svc_last_poll >= AgSvcPollInterval())
     {
      AgSvcPoll(now);
      return;
     }
   bool send_ready = g_svc_tg_on && now >= g_svc_next_send && now >= g_svc_retry_until
                     && now >= g_svc_backoff_until;
   //--- after a Telegram outage of 60 s or more the S11 notice goes first,
   //--- then the backlog, oldest first; a shorter outage just resumes
   if(send_ready && g_svc_fail_since != 0 && now - g_svc_fail_since >= AG_SVC_S11_SECONDS)
     {
      AgTgCommon c;
      AgSvcCommonNow(c, g_svc_live == AG_SVC_LIVE_FRESH);
      string text = AgSvcFinish(AgSvcTextS11(c, g_svc_fail_since, now, g_out_count), 0, 0, 0, AgSvcBuildLineOf("S11"));
      if(AgSvcSendText(text, 0, "S11", AG_SVC_TIMEOUT_MS, now))
         g_svc_fail_since = 0;
      return;
     }
   if(send_ready && g_out_count > 0)
     {
      if(AgSvcSendFirst(now, AG_SVC_TIMEOUT_MS))
         g_svc_fail_since = 0;
      return;
     }
   //--- the network heartbeat, only while the guardian's timer runs (item 3)
   if(g_svc_ping_on && g_svc_live == AG_SVC_LIVE_FRESH && now - g_svc_last_ping >= AG_SVC_PING_SECONDS)
     {
      AgSvcPing(now);
      return;
     }
   if(g_svc_cmd_on && now - g_svc_last_poll >= AgSvcPollInterval())
      AgSvcPoll(now);
  }

//+------------------------------------------------------------------+
//| THE LOOP (1.13)                                                  |
//+------------------------------------------------------------------+
void AgSvcStartLogin(const long login)
  {
   g_svc_login        = login;
   g_ag_login         = login;   // Persist.mqh's names: AgGvHeartbeat, AgGvInstance
   double ack         = 0.0;
   GlobalVariableGet(AgGvTgAck(login), ack);
   g_svc_ack          = (long)ack;
   g_svc_enq_upto     = g_svc_ack;
   g_svc_have_snap    = false;
   g_svc_snap_build   = "";
   g_svc_event_count  = 0;
   ArrayResize(g_svc_events, 0);
   g_svc_consumed_count = 0;
   ArrayResize(g_svc_consumed, 0);
   g_svc_hold         = false;
   g_svc_last_s2_local = 0;
   g_out_count        = 0;
   ArrayResize(g_out_text, 0);
   ArrayResize(g_out_cls, 0);
   ArrayResize(g_out_seq, 0);
   ArrayResize(g_out_ack, 0);
   ArrayResize(g_out_local, 0);
   ArrayResize(g_out_notkept, 0);
   ArrayResize(g_out_heldback, 0);
   ArrayResize(g_out_silent, 0);
   g_svc_live         = AG_SVC_LIVE_UNKNOWN;
   g_svc_seen_fresh   = false;
   g_svc_alerted      = false;
   g_svc_s14_anchor   = 0;
   g_svc_lock_count   = 0;
   ArrayResize(g_svc_lock_times, 0);
   //--- the Telegram lock: a login change closes the open card (3.2 step 10) and
   //--- ends a request in flight, whose result is now out of reach
   AgSvcCardClose();
   AgSvcOpClear();
   g_svc_req_stamp = 0;
   g_svc_req_card  = 0;
   g_svc_req_msg   = 0;
   g_svc_req_code  = 0;
  }

void AgSvcLoop()
  {
   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   if(login <= 0)
      return;   // not logged in yet
   if(login != g_svc_login)
      AgSvcStartLogin(login);
   datetime now = TimeLocal();
   double hb = 0.0, id = 0.0;
   int live = AgSvcReadLive(hb, id, now);   // the mutex heartbeat first, then the queue
   AgSvcReadQueue();
   //--- with Telegram off nothing is converted, reported or acknowledged, so
   //--- the guardian's queue keeps its own bound and a later start with
   //--- Telegram on still finds what it holds
   if(g_svc_tg_on)
     {
      AgSvcReadRefusal();
      AgSvcConvert(now);
     }
   AgSvcLiveness(live, hb, id, now);
   AgSvcReportRefusal();
   AgSvcStatusSlot(now);
   if(g_svc_tg_on)
      AgSvcCardTick(now);   // the Telegram lock: the card's timers and the guardian's result
   AgSvcNetwork(now);
  }

//--- at the stop signal, one last pass: an unsent stop at a terminal close,
//--- reason 9, gets one attempt with the option's own 1500 ms (TG-13 (B))
void AgSvcFinalPass()
  {
   if(!g_svc_tg_on || g_svc_login <= 0)
      return;
   datetime now = TimeLocal();
   if(now < g_svc_retry_until)
      return;
   AgSvcReadQueue();
   for(int i = 0; i < g_svc_event_count; i++)
     {
      AgTgEvent e = g_svc_events[i];
      if(e.code != AG_TG_S2 || (int)e.x[0] != 9 || e.seq <= g_svc_ack)
         continue;
      long delay = (long)now - e.local_t;
      string text = AgSvcFinish(AgSvcRender(e), 0, 0, delay > AG_SVC_DELAY_SECONDS ? delay : 0, AgSvcBuildLineOf("S2"));
      //--- acknowledged only when nothing older waits, so nothing is skipped;
      //--- one attempt, as TG-13 (B) has it, so no plain text second request:
      //--- a 400 leaves the stop queued for the next start, which sends it
      if(AgSvcSendText(text, e.seq, "S2", AG_SVC_FINAL_TIMEOUT_MS, now, false) && i == 0 && g_out_count == 0)
         AgSvcAck(e.seq);
      return;
     }
  }

void OnStart()
  {
   g_svc_started = TimeLocal();
   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   bool token_empty = (TelegramToken == "");
   bool chat_empty  = (TelegramChatId == "");
   bool url_empty   = (NetworkHeartbeatUrl == "");
   bool token_ok    = AgTgTokenValid(TelegramToken);
   bool chat_ok     = AgTgChatIdValid(TelegramChatId);
   bool url_ok      = AgTgPingUrlValid(NetworkHeartbeatUrl);
   string telegram  = (token_empty || chat_empty) ? "off:empty"
                      : ((token_ok && chat_ok) ? "on" : "off:malformed");
   string heartbeat = AgTgChannelState(url_empty, url_ok);
   g_svc_tg_on   = (telegram == "on");
   g_svc_cmd_on  = g_svc_tg_on;
   g_svc_ping_on = (heartbeat == "on");
   if(!token_empty && !token_ok)
      AgWarn("alerts config|TelegramToken is malformed, Telegram is off; the guardian is unaffected");
   if(!chat_empty && !chat_ok)
      AgWarn("alerts config|TelegramChatId is malformed, Telegram is off; the guardian is unaffected");
   if(!url_empty && !url_ok)
      AgWarn("alerts config|NetworkHeartbeatUrl is malformed, the network heartbeat is off; the guardian is unaffected");
   //--- the language, read once: a value outside the list reads as English and Telegram stays on
   bool language_known = false;
   g_svc_hebrew = (AgTgLanguageOf((int)TelegramLanguage, language_known) == AG_TG_LANG_HEBREW);
   if(!language_known)
      AgWarn("alerts config|TelegramLanguage is not a known value, English is used; Telegram stays on");
   g_svc_command_count = AgTgAllCommandTexts(g_svc_commands);
   //--- the Telegram lock: the eleven lock texts, each matched whole whatever the
   //--- language input says (PTL-6 Q15), and this start's session number (16.3)
   g_svc_lock_text_count = AgTgLockCommandTexts(g_svc_lock_texts);
   g_svc_session         = (long)g_svc_started;
   AgInfo(AgTgServiceStartedLine(AG_SVC_BUILD_LABEL, login, telegram, heartbeat, g_svc_cmd_on ? "on" : "off"));
   AgInfo("alerts language|set=" + (g_svc_hebrew ? "he" : "en"));

   while(!IsStopped())
     {
      AgSvcLoop();
      Sleep(1000);
     }
   AgSvcFinalPass();
   AgInfo(AgTgStoppingLine(g_out_count + g_svc_event_count));
  }
