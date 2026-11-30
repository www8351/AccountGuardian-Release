//+------------------------------------------------------------------+
//| AccountGuardian - AlertQueue.mqh                                 |
//| The alert queue between the guardian and the alerts service,     |
//| TG-1 (B), design addendum items 1 and 2: the event codes, the    |
//| event and snapshot records, the serializer and the parser, the   |
//| pure producer helpers and the new journal line formatters.       |
//| Shared by the EA, the alerts service and the vectors script.     |
//|                                                                  |
//| CODES AND NUMBERS ONLY. No Hebrew, no secret and no URL passes   |
//| through this file or the queue it describes: the Hebrew lives in |
//| AlertText.mqh and is rendered by the service at send time.       |
//| THIS FILE WRITES NOTHING. The one file call here opens the queue |
//| for reading; the EA's writer and its quarantine live in the EA,  |
//| so nothing the service includes from here can write a file.      |
//| No trade calls (static-structure rule, SPEC 1).                  |
//+------------------------------------------------------------------+
#ifndef AG_ALERT_QUEUE_MQH
#define AG_ALERT_QUEUE_MQH

//--- AgChecksum, the checksum convention of the other four files, and
//--- AG_FILES_DIR. Persist.mqh pulls in Log, Clock, State and Pnl.
#include <AccountGuardian/Persist.mqh>

#define AG_TGQ_MAGIC          "AGTGQ"
#define AG_TGQ_FORMAT_VERSION 1
#define AG_TGQ_MAX_EVENTS     50     // plan 6.4.4
#define AG_TGQ_X_COUNT        8
#define AG_TGQ_MAX_NUMBER_CHARS 32   // a decimal field longer than this is no number the EA writes

//--- event codes, the plan's catalog rows (addendum 1.11)
#define AG_TG_S1    1
#define AG_TG_S2    2
#define AG_TG_S3    3
#define AG_TG_S4    4
#define AG_TG_S5    5    // Manual Lockout engaged, at the engagement only (ML-17 (A), ML-30)
#define AG_TG_S7    7
#define AG_TG_S8    8
#define AG_TG_S9    9
#define AG_TG_S10   10
#define AG_TG_S12   12
#define AG_TG_S15   15
#define AG_TG_S16   16
#define AG_TG_S17   17
#define AG_TG_S18   18
#define AG_TG_S19   19
#define AG_TG_S20   20
#define AG_TG_S21   21
#define AG_TG_S22   22
#define AG_TG_S24   24
#define AG_TG_S25   25   // Manual Lockout's own end, released or locked again (ML-17 (A))
#define AG_TG_S6C   61
#define AG_TG_S6H   62
#define AG_TG_S6F   63

//--- the guardian state on the queue is the ENUM_AG_STATE value; the
//--- service adds one more for a guardian that is not running
#define AG_TG_STATE_NOT_RUNNING 5

//--- how the common result line reads (addendum 1.2)
#define AG_TG_PNL_ACTIVE 0   // pnl is the day result, limit the enforced limit
#define AG_TG_PNL_LOCKED 1   // pnl is equity minus base_snap, limit is limit_snap
#define AG_TG_PNL_NONE   2   // not computed yet

//--- one event, a V line. A simple structure: numbers only.
struct AgTgEvent
  {
   long     seq;
   int      code;
   long     server_t;   // TimeCurrent at the event
   long     local_t;    // TimeLocal at the event
   int      state;
   int      pnl_mode;
   double   balance;
   double   equity;
   double   pnl;
   double   limit;
   double   x[8];       // AG_TGQ_X_COUNT, per code (addendum 1.11), unused fields 0
  };

//--- the guardian's state as the service sees it, the N line (addendum 2)
struct AgTgSnapshot
  {
   long     local_t;
   long     server_t;
   int      state;
   int      reason;
   int      seconds_in_state;
   int      connected;
   int      block;
   int      pnl_mode;
   double   balance;
   double   floating;
   double   equity;
   double   pnl;
   double   limit;
   double   live_limit;
   double   enforced_limit;
   double   peak;
   double   peak_level;
   long     anchor;
   long     locked_until;
   double   limit_snap;
   double   base_snap;
   double   percent;
   double   currency;
   int      sweep_open;
   int      sweep_held;
  };

//+------------------------------------------------------------------+
//| Names. The login is a parameter so the service, which follows    |
//| the account, and the vectors use the same helpers as the EA.     |
//+------------------------------------------------------------------+
string AgTgQueuePath(const long login) { return AG_FILES_DIR + "\\tgqueue_" + (string)login + ".dat"; }
string AgGvTgAck(const long login)     { return "AG_TGACK_" + (string)login; }
string AgGvTgRefused(const long login) { return "AG_TGREFUSED_" + (string)login; }
string AgGvTgRefSeen(const long login) { return "AG_TGREFSEEN_" + (string)login; }
//--- the personal Telegram lock (PTL-5 Q1 (A), Q4 (A)): the request the
//--- service writes at the Lock press, and the result the EA writes back
string AgGvTgLockReq(const long login) { return "AG_TGLOCKREQ_" + (string)login; }
string AgGvTgLockRes(const long login) { return "AG_TGLOCKRES_" + (string)login; }

string AgTgCodeText(const int code)
  {
   switch(code)
     {
      case AG_TG_S6C: return "S6C";
      case AG_TG_S6H: return "S6H";
      case AG_TG_S6F: return "S6F";
     }
   return "S" + (string)code;
  }

bool AgTgCodeKnown(const int code)
  {
   switch(code)
     {
      case AG_TG_S1:  case AG_TG_S2:  case AG_TG_S3:  case AG_TG_S4:
      case AG_TG_S7:  case AG_TG_S8:  case AG_TG_S9:  case AG_TG_S10:
      case AG_TG_S12: case AG_TG_S15: case AG_TG_S16: case AG_TG_S17:
      case AG_TG_S18: case AG_TG_S19: case AG_TG_S20: case AG_TG_S21:
      case AG_TG_S22: case AG_TG_S24: case AG_TG_S6C: case AG_TG_S6H:
      case AG_TG_S6F: case AG_TG_S5:  case AG_TG_S25:
         return true;
     }
   return false;
  }

//--- ML-35 (1): the deinit reasons that send no Telegram message of their
//--- own, no stop, no start and no merged restart message: a chart timeframe
//--- or symbol change, reason 3, alone. The EA, the service and the vectors
//--- share this one definition.
bool AgTgSilentReason(const int reason) { return reason == REASON_CHARTCHANGE; }

//--- ML-37: after such a change, S3 is silenced only for the same SAFE_HALT
//--- an S3 already announced, known by its halt time on record; a SAFE_HALT
//--- new at that init, or no halt time on record (0), always sends S3
bool AgTgS3Silenced(const bool quiet_start, const datetime announced, const datetime halt_time)
  {
   return quiet_start && announced != 0 && announced == halt_time;
  }

//--- ML-37: the halt time, x[1], of the last S3 among the events, or none
//--- when no S3 is among them; the EA reads it over the events a successful
//--- queue write carried
datetime AgTgS3HaltTimeIn(const AgTgEvent &events[], const int count, const datetime none)
  {
   datetime t = none;
   for(int i = 0; i < count; i++)
      if(events[i].code == AG_TG_S3)
         t = (datetime)(long)events[i].x[1];
   return t;
  }

//--- digits only, with an optional leading minus
bool AgTgIsInteger(const string s)
  {
   int n = StringLen(s);
   if(n == 0)
      return false;
   int start = (StringGetCharacter(s, 0) == '-') ? 1 : 0;
   if(start == n)
      return false;
   for(int i = start; i < n; i++)
     {
      ushort ch = StringGetCharacter(s, i);
      if(ch < '0' || ch > '9')
         return false;
     }
   return true;
  }

//--- an integer, or digits with one decimal point, optional leading minus
bool AgTgIsNumber(const string s)
  {
   int n = StringLen(s);
   if(n == 0)
      return false;
   int  start  = (StringGetCharacter(s, 0) == '-') ? 1 : 0;
   bool dot    = false;
   int  digits = 0;
   for(int i = start; i < n; i++)
     {
      ushort ch = StringGetCharacter(s, i);
      if(ch == '.')
        {
         if(dot)
            return false;
         dot = true;
         continue;
        }
      if(ch < '0' || ch > '9')
         return false;
      digits++;
     }
   return digits > 0;
  }

//+------------------------------------------------------------------+
//| THE FIELD READERS. Each checks the text and the range before it  |
//| converts, so no value taken from the file depends on how a       |
//| conversion treats an overflow: a whole number must fit its type, |
//| a decimal must be at most AG_TGQ_MAX_NUMBER_CHARS characters and |
//| finite. A field that fails is a line that fails.                 |
//+------------------------------------------------------------------+
//--- an integer whose magnitude, leading zeros aside, is at most the
//--- magnitude given as digits
bool AgTgIntegerWithin(const string s, const string max_magnitude)
  {
   if(!AgTgIsInteger(s))
      return false;
   int n     = StringLen(s);
   int start = (StringGetCharacter(s, 0) == '-') ? 1 : 0;
   while(start < n - 1 && StringGetCharacter(s, start) == '0')
      start++;
   int len     = n - start;
   int max_len = StringLen(max_magnitude);
   if(len != max_len)
      return len < max_len;
   for(int i = 0; i < len; i++)
     {
      ushort a = StringGetCharacter(s, start + i);
      ushort b = StringGetCharacter(max_magnitude, i);
      if(a != b)
         return a < b;
     }
   return true;
  }

bool AgTgReadLong(const string s, long &v)
  {
   if(!AgTgIntegerWithin(s, "9223372036854775807"))
      return false;
   v = StringToInteger(s);
   return true;
  }

bool AgTgReadInt(const string s, int &v)
  {
   if(!AgTgIntegerWithin(s, "2147483647"))
      return false;
   v = (int)StringToInteger(s);
   return true;
  }

bool AgTgReadDouble(const string s, double &v)
  {
   if(StringLen(s) > AG_TGQ_MAX_NUMBER_CHARS || !AgTgIsNumber(s))
      return false;
   v = StringToDouble(s);
   return MathIsValidNumber(v);
  }

//--- the build label token: 1 to 16 capital ASCII letters and digits
bool AgTgIsLabel(const string s)
  {
   int n = StringLen(s);
   if(n < 1 || n > 16)
      return false;
   for(int i = 0; i < n; i++)
     {
      ushort ch = StringGetCharacter(s, i);
      if(!((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')))
         return false;
     }
   return true;
  }

int AgTgCodeFromText(const string t)
  {
   if(t == "S6C") return AG_TG_S6C;
   if(t == "S6H") return AG_TG_S6H;
   if(t == "S6F") return AG_TG_S6F;
   if(StringLen(t) < 2 || StringGetCharacter(t, 0) != 'S')
      return 0;
   string digits = StringSubstr(t, 1);
   int    code   = 0;
   if(!AgTgIsInteger(digits) || StringGetCharacter(digits, 0) == '-' || !AgTgReadInt(digits, code))
      return 0;
   return AgTgCodeKnown(code) ? code : 0;
  }

//--- money at 2 decimals, never a non finite token
string AgTgMoney(const double v)
  {
   if(!MathIsValidNumber(v))
      return "0.00";
   string s = DoubleToString(v, 2);
   if(s == "-0.00")
      s = "0.00";
   return s;
  }

//--- an x field: an integer when the value is whole, else 2 decimals
string AgTgNum(const double v)
  {
   if(!MathIsValidNumber(v))
      return "0";
   double r = MathRound(v);
   if(MathAbs(v - r) < 0.000001 && MathAbs(r) < 1000000000000000.0)
      return (string)(long)r;
   return AgTgMoney(v);
  }

//+------------------------------------------------------------------+
//| THE TELEGRAM LOCK, the personal edition (PTL-1; PTL-5 Q1 (A),    |
//| Q3 (B), Q4 (A); section 16 of the plan of the personal Telegram  |
//| lock). The service writes one request number at the Lock press,  |
//| the EA writes one result number back, each on its own global     |
//| variable named above, and the card's buttons carry a short data  |
//| text. Pure functions of their arguments: no clock is read and no |
//| global variable is touched here; the callers read the clocks and |
//| make the one write each.                                         |
//+------------------------------------------------------------------+
//--- the request, V = T * 1,000,000 + F * 100,000 + P * 10 + K (16.1)
#define AG_TGLOCK_T_MIN           1000000000   // T, whole seconds of the service's local clock at the press
#define AG_TGLOCK_T_MAX           4102444800
#define AG_TGLOCK_V_LIMIT         9007199254740992.0   // 2^53: every whole number below it is exact in a double
#define AG_TGLOCK_FORM_DURATION   1   // equals AG_ML_FORM_DURATION of the lockout
#define AG_TGLOCK_FORM_END_OF_DAY 2   // equals AG_ML_FORM_END_OF_DAY of the lockout
#define AG_TGLOCK_DAY_MOD         10000
#define AG_TGLOCK_MAX_AGE         15   // seconds between T and the EA's own local clock (PTL-6 Q3)
//--- the result, R = T * 100 + C (16.2)
#define AG_TGLOCK_RES_ENGAGED     1
#define AG_TGLOCK_RES_EXTENDED    2
#define AG_TGLOCK_RES_REFUSED     10   // plus the lockout's own refusal code, 11 to 16
#define AG_TGLOCK_RES_TOO_OLD     30
#define AG_TGLOCK_RES_DAY_MOVED   32
#define AG_TGLOCK_RES_PANEL       33
//--- the button data, L|<session>|<card>|<action> (16.3)
#define AG_TGLOCK_CARD_MAX        99999
#define AG_TGLOCK_DATA_MAX_BYTES  64
//--- why no card is offered (3.2 step 2, Q10 (A), Q12 (A)), the lines of draft L12
#define AG_TGLOCK_WHY_NOT_RUNNING 1
#define AG_TGLOCK_WHY_SYNCING     2
#define AG_TGLOCK_WHY_SAFE_HALT   3
#define AG_TGLOCK_WHY_NOT_PRIVATE 4
//--- the short answers to a press (draft L15)
#define AG_TGLOCK_ANSWER_SENT     1
#define AG_TGLOCK_ANSWER_CLOSED   2
#define AG_TGLOCK_ANSWER_USED     3

//--- K, the check digit of a request
int AgTgLockDigit(const long t, const int form, const int p)
  {
   return (int)((t + 7 * form + 13 * p) % 10);
  }

//--- V of a request; exact in a double for every T, F and P of its ranges
long AgTgLockPack(const long t, const int form, const int p)
  {
   return t * 1000000 + (long)form * 100000 + (long)p * 10 + AgTgLockDigit(t, form, p);
  }

//--- the four fields of a value read from the global variable; false when
//--- it is not a whole number from 0 to below 2^53
bool AgTgLockUnpack(const double v, long &t, int &form, int &p, int &k)
  {
   t    = 0;
   form = 0;
   p    = 0;
   k    = 0;
   if(!MathIsValidNumber(v) || v < 0.0 || v >= AG_TGLOCK_V_LIMIT || v != MathFloor(v))
      return false;
   long n = (long)v;
   long r = n % 1000000;
   t    = n / 1000000;
   form = (int)(r / 100000);
   p    = (int)((r % 100000) / 10);
   k    = (int)(r % 10);
   return true;
  }

//--- a request the guardian may act on: decodable, its check digit right,
//--- T in its range, and either a duration of 15, 30 or 60 minutes or the
//--- end of the day with its day number; anything else is refused as not
//--- understood, code 15 (16.1, Q16: no typed end time)
bool AgTgLockValid(const double v, long &t, int &form, int &p)
  {
   int k = 0;
   if(!AgTgLockUnpack(v, t, form, p, k))
      return false;
   if(k != AgTgLockDigit(t, form, p))
      return false;
   if(t < AG_TGLOCK_T_MIN || t > AG_TGLOCK_T_MAX)
      return false;
   if(form == AG_TGLOCK_FORM_DURATION)
      return p == 15 || p == 30 || p == 60;
   return form == AG_TGLOCK_FORM_END_OF_DAY;
  }

//--- PTL-6 Q3: the one check on the computer's local clock, which can only
//--- refuse; the EA passes its own local clock, and both directions count
bool AgTgLockAgeOk(const long now_local, const long t)
  {
   long d = now_local - t;
   if(d < 0)
      d = -d;
   return d <= AG_TGLOCK_MAX_AGE;
  }

//--- P of an end of day request: the day number of the next daily anchor
//--- after server time t, through AgNextDayAnchor, the one day boundary
int AgTgLockDayNumber(const datetime t)
  {
   return (int)(((long)AgNextDayAnchor(t) / 86400) % AG_TGLOCK_DAY_MOD);
  }

//--- a value equal to the one seen is ignored; any other is new, a smaller one included
bool AgTgLockIsNew(const double v, const double seen) { return v != seen; }

//--- R of a result: the request's stamp and the code of 16.2
long AgTgLockResPack(const long t, const int code) { return t * 100 + code; }

bool AgTgLockResKnown(const int code)
  {
   return code == AG_TGLOCK_RES_ENGAGED || code == AG_TGLOCK_RES_EXTENDED
       || (code >= AG_TGLOCK_RES_REFUSED + 1 && code <= AG_TGLOCK_RES_REFUSED + 6)
       || code == AG_TGLOCK_RES_TOO_OLD || code == AG_TGLOCK_RES_DAY_MOVED || code == AG_TGLOCK_RES_PANEL;
  }

//--- the stamp and the code of a result read back; false when the value is
//--- not a whole number from 0 to below 2^53 or the code is not one of 16.2
bool AgTgLockResUnpack(const double r, long &t, int &code)
  {
   t    = 0;
   code = 0;
   if(!MathIsValidNumber(r) || r < 0.0 || r >= AG_TGLOCK_V_LIMIT || r != MathFloor(r))
      return false;
   long n = (long)r;
   t    = n / 100;
   code = (int)(n % 100);
   return AgTgLockResKnown(code);
  }

//--- the actions a button carries: the four choices, Back and Lock
bool AgTgLockActionKnown(const string a)
  {
   return a == "15" || a == "30" || a == "60" || a == "EOD" || a == "BACK" || a == "LOCK";
  }

string AgTgLockCallbackData(const long session, const int card, const string action)
  {
   return "L|" + (string)session + "|" + (string)card + "|" + action;
  }

//--- a press counts only when its data parses and names this session and
//--- the open card (16.3). why names a drop: data, session or closed.
//--- open_card is 0 while no card is open. Every number is read back to the
//--- same text, so no leading zero or sign passes.
bool AgTgLockCallbackParse(const string data, const long session, const int open_card,
                           string &action, string &why)
  {
   action = "";
   why    = "data";
   if(StringLen(data) > AG_TGLOCK_DATA_MAX_BYTES)
      return false;
   string f[];
   if(StringSplit(data, '|', f) != 4 || f[0] != "L" || !AgTgLockActionKnown(f[3]))
      return false;
   if(StringLen(f[1]) != 10 || !AgTgIsInteger(f[1]) || StringLen(f[2]) < 1 || StringLen(f[2]) > 5
      || !AgTgIsInteger(f[2]))
      return false;
   long s = StringToInteger(f[1]);
   int  c = (int)StringToInteger(f[2]);
   if(f[1] != (string)s || f[2] != (string)c || s < 1000000000 || c < 1 || c > AG_TGLOCK_CARD_MAX)
      return false;
   if(s != session)
     {
      why = "session";
      return false;
     }
   if(open_card <= 0 || c != open_card)
     {
      why = "closed";
      return false;
     }
   action = f[3];
   why    = "";
   return true;
  }

//+------------------------------------------------------------------+
//| THE SERIALIZER, format version 1 (addendum 1.2).                 |
//+------------------------------------------------------------------+
string AgTgEventLine(const AgTgEvent &e)
  {
   string s = "V|" + (string)e.seq + "|" + AgTgCodeText(e.code)
            + "|" + (string)e.server_t + "|" + (string)e.local_t
            + "|" + (string)e.state + "|" + (string)e.pnl_mode
            + "|" + AgTgMoney(e.balance) + "|" + AgTgMoney(e.equity)
            + "|" + AgTgMoney(e.pnl) + "|" + AgTgMoney(e.limit);
   for(int i = 0; i < AG_TGQ_X_COUNT; i++)
      s += "|" + AgTgNum(e.x[i]);
   return s;
  }

//--- build is the label token, capital ASCII letters
string AgTgSnapshotLine(const AgTgSnapshot &n, const string build)
  {
   return "N|" + (string)n.local_t + "|" + (string)n.server_t + "|" + build
        + "|" + (string)n.state + "|" + (string)n.reason + "|" + (string)n.seconds_in_state
        + "|" + (string)n.connected + "|" + (string)n.block + "|" + (string)n.pnl_mode
        + "|" + AgTgMoney(n.balance) + "|" + AgTgMoney(n.floating) + "|" + AgTgMoney(n.equity)
        + "|" + AgTgMoney(n.pnl) + "|" + AgTgMoney(n.limit) + "|" + AgTgMoney(n.live_limit)
        + "|" + AgTgMoney(n.enforced_limit) + "|" + AgTgMoney(n.peak) + "|" + AgTgMoney(n.peak_level)
        + "|" + (string)n.anchor + "|" + (string)n.locked_until
        + "|" + AgTgMoney(n.limit_snap) + "|" + AgTgMoney(n.base_snap)
        + "|" + AgTgMoney(n.percent) + "|" + AgTgMoney(n.currency)
        + "|" + (string)n.sweep_open + "|" + (string)n.sweep_held;
  }

string AgTgQueueSerialize(const long login, const long next_seq, const long latch_anchor,
                          const int s9_mask, const string snapshot_line,
                          const AgTgEvent &events[], const int count)
  {
   string body = AG_TGQ_MAGIC + "|" + (string)AG_TGQ_FORMAT_VERSION + "|" + (string)login + "\n";
   body += "E|" + (string)next_seq + "|" + (string)latch_anchor + "|" + (string)s9_mask + "\n";
   body += snapshot_line + "\n";
   for(int i = 0; i < count; i++)
      body += AgTgEventLine(events[i]) + "\n";
   body += "C|" + (string)AgChecksum(body) + "\n";
   return body;
  }

//+------------------------------------------------------------------+
//| THE PARSER. Acts only on a whole file: every character printable |
//| ASCII or a line end, the header, E, N and C lines parsing, the   |
//| checksum verifying, every field read within its type, at most    |
//| AG_TGQ_MAX_EVENTS V lines in ascending seq, else nothing is      |
//| taken (addendum 1.2, 1.7, 1.12). Pure on the text the reader     |
//| returns.                                                         |
//+------------------------------------------------------------------+
bool AgTgEventParse(const string line, AgTgEvent &e)
  {
   string f[];
   if(StringSplit(line, '|', f) != 11 + AG_TGQ_X_COUNT || f[0] != "V")
      return false;
   int code = AgTgCodeFromText(f[2]);
   if(code == 0)
      return false;
   long   seq = 0, server_t = 0, local_t = 0;
   int    state = 0, pnl_mode = 0;
   double balance = 0.0, equity = 0.0, pnl = 0.0, limit = 0.0;
   if(!AgTgReadLong(f[1], seq) || !AgTgReadLong(f[3], server_t) || !AgTgReadLong(f[4], local_t)
      || !AgTgReadInt(f[5], state) || !AgTgReadInt(f[6], pnl_mode)
      || !AgTgReadDouble(f[7], balance) || !AgTgReadDouble(f[8], equity)
      || !AgTgReadDouble(f[9], pnl) || !AgTgReadDouble(f[10], limit))
      return false;
   for(int i = 0; i < AG_TGQ_X_COUNT; i++)
     {
      double x = 0.0;
      if(!AgTgReadDouble(f[11 + i], x))
         return false;
      e.x[i] = x;
     }
   e.seq      = seq;
   e.code     = code;
   e.server_t = server_t;
   e.local_t  = local_t;
   e.state    = state;
   e.pnl_mode = pnl_mode;
   e.balance  = balance;
   e.equity   = equity;
   e.pnl      = pnl;
   e.limit    = limit;
   return e.seq > 0;
  }

bool AgTgSnapshotParse(const string line, AgTgSnapshot &n, string &build)
  {
   string f[];
   if(StringSplit(line, '|', f) != 27 || f[0] != "N" || !AgTgIsLabel(f[3]))
      return false;
   AgTgSnapshot r;
   if(!AgTgReadLong(f[1], r.local_t) || !AgTgReadLong(f[2], r.server_t)
      || !AgTgReadInt(f[4], r.state) || !AgTgReadInt(f[5], r.reason)
      || !AgTgReadInt(f[6], r.seconds_in_state) || !AgTgReadInt(f[7], r.connected)
      || !AgTgReadInt(f[8], r.block) || !AgTgReadInt(f[9], r.pnl_mode)
      || !AgTgReadDouble(f[10], r.balance) || !AgTgReadDouble(f[11], r.floating)
      || !AgTgReadDouble(f[12], r.equity) || !AgTgReadDouble(f[13], r.pnl)
      || !AgTgReadDouble(f[14], r.limit) || !AgTgReadDouble(f[15], r.live_limit)
      || !AgTgReadDouble(f[16], r.enforced_limit) || !AgTgReadDouble(f[17], r.peak)
      || !AgTgReadDouble(f[18], r.peak_level) || !AgTgReadLong(f[19], r.anchor)
      || !AgTgReadLong(f[20], r.locked_until) || !AgTgReadDouble(f[21], r.limit_snap)
      || !AgTgReadDouble(f[22], r.base_snap) || !AgTgReadDouble(f[23], r.percent)
      || !AgTgReadDouble(f[24], r.currency) || !AgTgReadInt(f[25], r.sweep_open)
      || !AgTgReadInt(f[26], r.sweep_held))
      return false;
   n     = r;
   build = f[3];
   return true;
  }

bool AgTgQueueParse(const string text, long &login, long &next_seq, long &latch_anchor,
                    int &s9_mask, AgTgSnapshot &snap, string &build,
                    AgTgEvent &events[], int &count, string &why)
  {
   count = 0;
   ArrayResize(events, 0);
   why   = "";
   int text_len = StringLen(text);
   for(int i = 0; i < text_len; i++)
     {
      ushort ch = StringGetCharacter(text, i);
      if(ch > 126 || (ch < 32 && ch != '\n' && ch != '\r'))
        {
         why = "not printable ASCII";
         return false;
        }
     }
   string lines[];
   int n = StringSplit(text, '\n', lines);
   string body = "";
   int c_index = -1;
   for(int i = 0; i < n; i++)
     {
      string l = lines[i];
      int len = StringLen(l);
      if(len > 0 && StringGetCharacter(l, len - 1) == '\r')
         l = StringSubstr(l, 0, len - 1);
      lines[i] = l;
      if(StringFind(l, "C|") == 0)
        {
         c_index = i;
         break;
        }
      body += l + "\n";
     }
   if(c_index < 0)
     {
      why = "no checksum line";
      return false;
     }
   if(lines[c_index] != "C|" + (string)AgChecksum(body))
     {
      why = "checksum mismatch";
      return false;
     }
   if(c_index < 3)
     {
      why = "too few lines";
      return false;
     }
   string h[];
   if(StringSplit(lines[0], '|', h) != 3 || h[0] != AG_TGQ_MAGIC
      || h[1] != (string)AG_TGQ_FORMAT_VERSION || !AgTgReadLong(h[2], login))
     {
      why = "bad header";
      return false;
     }
   string e[];
   if(StringSplit(lines[1], '|', e) != 4 || e[0] != "E"
      || !AgTgReadLong(e[1], next_seq) || !AgTgReadLong(e[2], latch_anchor) || !AgTgReadInt(e[3], s9_mask))
     {
      why = "bad E line";
      return false;
     }
   if(!AgTgSnapshotParse(lines[2], snap, build))
     {
      why = "bad N line";
      return false;
     }
   if(c_index - 3 > AG_TGQ_MAX_EVENTS)
     {
      why = "too many V lines";
      return false;
     }
   for(int i = 3; i < c_index; i++)
     {
      AgTgEvent ev;
      if(!AgTgEventParse(lines[i], ev))
        {
         why = "bad V line " + (string)(i + 1);
         return false;
        }
      if(count > 0 && ev.seq <= events[count - 1].seq)
        {
         why = "V lines out of order";
         return false;
        }
      ArrayResize(events, count + 1);
      events[count] = ev;
      count++;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| The reader, shared by the EA's load and the service's loop. Read |
//| only, shared flags, the handle closed at once (addendum 1.4).    |
//| false when the file cannot be opened this moment.                |
//+------------------------------------------------------------------+
bool AgTgQueueReadText(const string path, string &text)
  {
   text = "";
   int handle = FileOpen(path, FILE_READ | FILE_TXT | FILE_ANSI | FILE_SHARE_READ | FILE_SHARE_WRITE);
   if(handle == INVALID_HANDLE)
      return false;
   while(!FileIsEnding(handle))
      text += FileReadString(handle) + "\n";
   FileClose(handle);
   return true;
  }

//+------------------------------------------------------------------+
//| The queue model's pure operations.                               |
//+------------------------------------------------------------------+
//--- forget every event at or below the acknowledgement (addendum 1.6)
int AgTgQueueForget(AgTgEvent &events[], int &count, const long ack)
  {
   int keep = 0;
   for(int i = 0; i < count; i++)
     {
      if(events[i].seq <= ack)
         continue;
      if(keep != i)
         events[keep] = events[i];
      keep++;
     }
   int forgotten = count - keep;
   count = keep;
   ArrayResize(events, count);
   return forgotten;
  }

//--- numbering after a load (addendum 1.6): the larger of the file's next
//--- seq and the acknowledgement plus one, so a queue file lost while the
//--- acknowledgement survives never reuses a number the service has passed
long AgTgNextSeqAfterLoad(const long file_next_seq, const long ack)
  {
   return (file_next_seq > ack + 1) ? file_next_seq : ack + 1;
  }

//--- the bound (addendum 1.12): keep the oldest unacknowledged event and the
//--- newest max_events - 1, forget the ones between; returns how many
int AgTgQueueTrim(AgTgEvent &events[], int &count, const int max_events)
  {
   if(max_events < 2 || count <= max_events)
      return 0;
   int drop = count - max_events;
   for(int i = 1; i < max_events; i++)
      events[i] = events[i + drop];
   count = max_events;
   ArrayResize(events, count);
   return drop;
  }

//--- the Q3 name of an account wide block as its code, 1 to 4 in the
//--- AgTradeBlockName order, 0 when nothing blocks
int AgTgBlockCode(const string name)
  {
   if(name == "TERMINAL_TRADE_ALLOWED=false") return 1;
   if(name == "MQL_TRADE_ALLOWED=false")      return 2;
   if(name == "ACCOUNT_TRADE_ALLOWED=false")  return 3;
   if(name == "ACCOUNT_TRADE_EXPERT=false")   return 4;
   return 0;
  }

//+------------------------------------------------------------------+
//| S9, TG-3 (B): two levels, 50 and 80 percent, each fired once,    |
//| re-armed when the share falls to 10 points below it; every level |
//| re-arms when the anchor advances (the caller clears the mask).   |
//| The share is the plan's: the day reference minus pnl, over the   |
//| enforced limit, the day reference being the peak level plus the  |
//| enforced limit, so 100 percent is exactly the lock level.        |
//+------------------------------------------------------------------+
double AgTgShareUsed(const double peak_level, const double enforced_limit, const double pnl)
  {
   if(enforced_limit <= 0.0)
      return 0.0;
   return (peak_level + enforced_limit - pnl) / enforced_limit * 100.0;
  }

//--- mask bit 1 is the 50 level, bit 2 the 80 level, a set bit meaning
//--- fired and not yet re-armed. Returns the level that fires this pass, or 0.
int AgTgS9Step(const double share_pct, int &mask)
  {
   if((mask & 1) != 0 && share_pct <= 40.0)
      mask &= ~1;
   if((mask & 2) != 0 && share_pct <= 70.0)
      mask &= ~2;
   if(share_pct >= 80.0 && (mask & 2) == 0)
     {
      mask |= 3;
      return 80;
     }
   if(share_pct >= 50.0 && (mask & 1) == 0)
     {
      mask |= 1;
      return 50;
     }
   return 0;
  }

//+------------------------------------------------------------------+
//| THE NEW JOURNAL LINES, pure formatters. None carries a secret or |
//| a URL (plan 6.2.2): no formatter here takes one as an argument.  |
//+------------------------------------------------------------------+
//--- the EA (addendum 1.3, item 8)
string AgTgTradeBlockedLine(const string name, const string guardian)
  {
   return "trading blocked|state=" + name + "|guardian=" + guardian;
  }

string AgTgTradeRestoredLine(const string name, const string guardian)
  {
   return "trading restored|state=" + name + "|guardian=" + guardian;
  }

string AgTgQueueDeferredLine(const int attempts)
  {
   return "alerts queue write deferred|attempts=" + (string)attempts;
  }

string AgTgQueueLoadedLine(const int events, const long next_seq)
  {
   return "alerts queue loaded|events=" + (string)events + "|next_seq=" + (string)next_seq;
  }

string AgTgQueueQuarantinedLine(const string bad_path, const string why)
  {
   return "alerts queue quarantined|as=" + bad_path + "|why=" + why + "|an empty queue starts";
  }

string AgTgQueueOverflowLine(const int forgotten)
  {
   return "alerts queue overflow|forgotten=" + (string)forgotten + "|kept=the oldest and the newest";
  }

//--- the service (addendum 0.4)
string AgTgServiceStartedLine(const string build, const long login, const string telegram,
                              const string network_heartbeat, const string command)
  {
   return "alerts service started|build=" + build + "|login=" + (string)login
        + "|telegram=" + telegram + "|network_heartbeat=" + network_heartbeat
        + "|command=" + command;
  }

string AgTgSentLine(const long seq, const string cls, const int http, const int ms)
  {
   return "alerts sent|seq=" + (string)seq + "|class=" + cls + "|http=" + (string)http
        + "|ms=" + (string)ms;
  }

string AgTgFailedLine(const long seq, const string cls, const int http, const int err, const int ms)
  {
   return "alerts failed|seq=" + (string)seq + "|class=" + cls + "|http=" + (string)http
        + "|err=" + (string)err + "|ms=" + (string)ms;
  }

string AgTgPingLine(const int http, const int ms)
  {
   return "alerts ping|http=" + (string)http + "|ms=" + (string)ms;
  }

string AgTgPingSkippedLine(const string guardian, const int age)
  {
   return "alerts ping skipped|guardian=" + guardian + "|age=" + (string)age;
  }

string AgTgGuardianLine(const string state, const int age)
  {
   return "alerts guardian|state=" + state + "|age=" + (string)age;
  }

string AgTgInboundLine(const int matched, const int ignored)
  {
   return "alerts inbound|matched=" + (string)matched + "|ignored=" + (string)ignored;
  }

string AgTgStoppingLine(const int unsent)
  {
   return "alerts service stopping|unsent=" + (string)unsent;
  }

//--- the Telegram lock, the service's lines (section 17.3 of the plan of the
//--- personal Telegram lock): numbers and fixed words only, so that no line
//--- can carry the token, the chat id or a URL
string AgTgLockCardLine(const int id) { return "alerts lock|card|id=" + (string)id; }

string AgTgLockChoiceLine(const int id, const int form, const int value)
  {
   return "alerts lock|choice|id=" + (string)id + "|form="
        + (form == AG_TGLOCK_FORM_DURATION ? "duration" : "end_of_session") + "|value=" + (string)value;
  }

string AgTgLockArmedLine(const int id) { return "alerts lock|armed|id=" + (string)id; }

string AgTgLockRequestLine(const int id, const long stamp, const long value)
  {
   return "alerts lock|request|id=" + (string)id + "|stamp=" + (string)stamp + "|value=" + (string)value;
  }

string AgTgLockResultLine(const int id, const int code, const long ms)
  {
   return "alerts lock|result|id=" + (string)id + "|code=" + (string)code + "|ms=" + (string)ms;
  }

string AgTgLockNoAnswerLine(const int id) { return "alerts lock|no answer|id=" + (string)id; }

string AgTgLockTimedOutLine(const int id) { return "alerts lock|timed out|id=" + (string)id; }

//--- why is one of the fixed words closed, used, session, chat or data
string AgTgLockDroppedLine(const string why) { return "alerts lock|dropped|why=" + why; }

string AgTgLockNotOfferedLine(const int why)
  {
   string w = "not running";
   if(why == AG_TGLOCK_WHY_SYNCING)
      w = "syncing";
   else if(why == AG_TGLOCK_WHY_SAFE_HALT)
      w = "safe halt";
   else if(why == AG_TGLOCK_WHY_NOT_PRIVATE)
      w = "not private";
   return "alerts lock|not offered|why=" + w;
  }

#endif // AG_ALERT_QUEUE_MQH
