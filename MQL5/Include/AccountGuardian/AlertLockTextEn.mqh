//+------------------------------------------------------------------+
//| AccountGuardian - AlertLockTextEn.mqh                            |
//| The English texts of the Telegram lock, PTL-5 Q19 (A): the twin  |
//| of every text of AlertLockText.mqh, from the drafts PTL: L1 to   |
//| L16 of item 14 of docs/PLAN_TELEGRAM_ALERTS_ADDENDUM_TG1B.md,    |
//| the same lines in the same order with the same emoji, and the    |
//| seven English texts of the lock command, joined with the four    |
//| Hebrew ones by AgTgLockCommandTexts. Built on AgTgEnMessage and  |
//| the helpers of AlertTextEn.mqh. Every function here is a pure    |
//| function of its arguments: no file, no network call, no global   |
//| variable, no clock. Compiled by the alerts service and the       |
//| vectors script only, never by the EA. Saved as UTF-8 with a byte |
//| order mark, for the emoji. No trade calls (SPEC 1).              |
//+------------------------------------------------------------------+
#ifndef AG_ALERT_LOCK_TEXT_EN_MQH
#define AG_ALERT_LOCK_TEXT_EN_MQH

#include <AccountGuardian/AlertTextEn.mqh>
#include <AccountGuardian/AlertLockText.mqh>

//--- every text of the lock command (17.1): the four Hebrew texts first, then
//--- the seven English ones, each matched whole whatever the language input
//--- says (PTL-6 Q15)
int AgTgLockCommandTexts(string &out[])
  {
   int n = AgTgLockHebrewCommands(out);
   ArrayResize(out, n + 7);
   out[n]     = "Lock me";
   out[n + 1] = "LOCK";
   out[n + 2] = "Lock";
   out[n + 3] = "Lock Me";
   out[n + 4] = "lock";
   out[n + 5] = "lock me";
   out[n + 6] = "/lock";
   return n + 7;
  }

//--- the lock card (L1), sent when a lock text is read
string AgTgEnLockTextCard(const AgTgCommon &c)
  {
   return AgTgEnMessage("🔒 Manual Lockout from Telegram", c, "👇 Choose how long to lock. The next step asks you to confirm");
  }

//--- the trades and orders the lock will close, a line of the review: a zero
//--- count is left out, a line of zeros with it (F6); at 1 the singular
string AgTgEnLockTextSweep(const long positions, const long pendings)
  {
   string closed = "";
   if(positions == 1)
      closed = "1 open trade will be closed";
   else if(positions > 1)
      closed = (string)positions + " open trades will be closed";
   if(closed == "")
     {
      if(pendings == 1)
         return "🧹 1 pending order will be deleted";
      if(pendings > 1)
         return "🧹 " + (string)pendings + " pending orders will be deleted";
      return "";
     }
   if(pendings == 1)
      return "🧹 " + closed + " and 1 pending order deleted";
   if(pendings > 1)
      return "🧹 " + closed + " and " + (string)pendings + " pending orders deleted";
   return "🧹 " + closed;
  }

//--- the notes of the review (L13): the server clock not moving, and the
//--- account already locked until the effective end the guardian reports
string AgTgEnLockTextFrozenNote() { return "⏸️ The server clock is not moving. The lock ends when it moves again"; }

string AgTgEnLockTextAlreadyNote(const datetime until)
  {
   return "🔒 The account is already locked until " + AgTgStamp(until) + ". Only a later end extends the lock";
  }

//--- the review of a choice: a duration (L2) or the next day (L3), with the
//--- arguments of AgTgLockTextReview
string AgTgEnLockTextReview(const AgTgCommon &c, const int form, const long length, const datetime end,
                            const datetime local_end, const long positions, const long pendings,
                            const bool frozen, const datetime locked_until, const bool armed, const long arm_seconds)
  {
   string lines = "";
   if(form == AG_TGLOCK_FORM_DURATION)
      lines = "⌛ Duration: " + AgTgEnDuration(length) + "\n⏳ Locked until: about " + AgTgStamp(end) + ", server time";
   else
      lines = "⌛ Duration: until the next day\n⏳ Locked until: " + AgTgStamp(end) + " server time";
   lines += "\n🖥️ On the computer: " + AgTgStamp(local_end);
   lines = AgTgAdd(lines, AgTgEnLockTextSweep(positions, pendings));
   lines += "\n❗ The lock cannot be canceled or shortened";
   if(frozen)
      lines += "\n" + AgTgEnLockTextFrozenNote();
   if(locked_until > 0)
      lines += "\n" + AgTgEnLockTextAlreadyNote(locked_until);
   if(armed)
      lines += "\n🔒 Press Lock to confirm";
   else
      lines += "\n⏱️ The Lock button appears in " + AgEnSeconds(arm_seconds);
   return AgTgEnMessage("⚠️ Confirm the Manual Lockout", c, lines);
  }

//--- sent, waiting for the guardian (L4)
string AgTgEnLockTextSent(const AgTgCommon &c, const long seconds)
  {
   return AgTgEnMessage("🕓 Manual Lockout: sent to the guardian", c,
                        "🕓 Waiting for the guardian's answer, up to " + AgEnSeconds(seconds));
  }

//--- the verdicts: locked (L5), extended (L6)
string AgTgEnLockTextLocked(const AgTgCommon &c, const datetime end)
  {
   return AgTgEnMessage("🔒 Manual Lockout: the account is locked", c,
                        "⏳ Locked until: " + AgTgStamp(end) + "\n❗ The lock cannot be canceled or shortened");
  }

string AgTgEnLockTextExtended(const AgTgCommon &c, const datetime end)
  {
   return AgTgEnMessage("🔒 Manual Lockout: the lock is extended", c,
                        "⏳ Locked until: " + AgTgStamp(end) + "\n❗ The lock cannot be canceled or shortened");
  }

//--- the reason a request was not taken, by its result code of 16.2 (L8)
string AgTgEnLockTextReason(const int code)
  {
   switch(code)
     {
      case 14: return "the guardian is not in a state that allows it";
      case 16: return "the lockout record is not loaded";
      case 13: return "only an end later than the current lock extends it";
      case 11: return "the end passes the start of the next day";
      case 12: return "too soon";
      case 30: return "the request reached the guardian too late";
      case 32: return "the day changed between the review and the lock";
      case 33: return "a request from the panel on the computer is being handled";
     }
   return "the request was not understood";   // 15, and any code outside 16.2
  }

//--- not locked, with its reason (L7)
string AgTgEnLockTextRefused(const AgTgCommon &c, const int code)
  {
   return AgTgEnMessage("❌ Manual Lockout: the account was not locked", c, "🚫 Reason: " + AgTgEnLockTextReason(code));
  }

//--- no answer from the guardian within the wait (L9)
string AgTgEnLockTextNoAnswer(const AgTgCommon &c, const long seconds)
  {
   return AgTgEnMessage("❓ Manual Lockout: no answer from the guardian", c,
                        "⚠️ No answer came within " + AgEnSeconds(seconds) + ". It is not known whether the account is locked"
                        + "\n👀 Send status to see the state");
  }

//--- the review timed out (L10)
string AgTgEnLockTextTimedOut(const AgTgCommon &c)
  {
   return AgTgEnMessage("⌛ Manual Lockout: the review timed out", c, "🔓 Nothing was locked. Send lock to start again");
  }

//--- why no card is offered, by its AG_TGLOCK_WHY_ code (L12)
string AgTgEnLockTextWhy(const int why)
  {
   switch(why)
     {
      case AG_TGLOCK_WHY_SYNCING:     return "The guardian is syncing. Try again in a minute";
      case AG_TGLOCK_WHY_SAFE_HALT:   return "The guardian is in safe halt";
      case AG_TGLOCK_WHY_NOT_PRIVATE: return "Lock from Telegram works only in a private chat";
     }
   return "The guardian is not running";
  }

//--- Manual Lockout not available now, with the reason (L11)
string AgTgEnLockTextNotAvailable(const AgTgCommon &c, const int why)
  {
   return AgTgEnMessage("🚫 Manual Lockout is not available now", c, "ℹ️ " + AgTgEnLockTextWhy(why));
  }

//--- the button labels (L14), by the action the button carries
string AgTgEnLockTextButton(const string action)
  {
   if(action == "15")
      return "⏱️ 15 minutes";
   if(action == "30")
      return "⏱️ 30 minutes";
   if(action == "60")
      return "⏱️ 1 hour";
   if(action == "EOD")
      return "🌙 Until the next day";
   if(action == "BACK")
      return "↩️ Back";
   return "🔒 Lock";
  }

//--- the short answers to a press (L15), by their AG_TGLOCK_ANSWER_ code
string AgTgEnLockTextAnswer(const int which)
  {
   if(which == AG_TGLOCK_ANSWER_CLOSED)
      return "⛔ This message is closed. Send lock again";
   if(which == AG_TGLOCK_ANSWER_USED)
      return "⛔ This button was already used";
   return "✅ Sent to the guardian";
  }

//--- a press made while the service was not running (L16), once per start
string AgTgEnLockTextOldPress(const AgTgCommon &c)
  {
   return AgTgEnMessage("⚠️ Manual Lockout: an old press", c,
                        "🔓 A button was pressed while the alerts service was not running. Nothing was locked");
  }

#endif // AG_ALERT_LOCK_TEXT_EN_MQH
