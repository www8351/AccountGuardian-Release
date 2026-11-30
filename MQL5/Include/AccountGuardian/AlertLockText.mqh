//+------------------------------------------------------------------+
//| AccountGuardian - AlertLockText.mqh                              |
//| The Hebrew texts of the Telegram lock, PTL-5 Q19 (A): the lock   |
//| card, its review, the verdicts and the notices, the button       |
//| labels and the short answers to a press, from the drafts PTL: L1 |
//| to L16 of item 13 of docs/PLAN_TELEGRAM_ALERTS_ADDENDUM_TG1B.md, |
//| and the four Hebrew texts of the lock command. Built on          |
//| AgTgMessage and the common helpers of AlertText.mqh, which stays |
//| byte for byte. Every function here is a pure function of its     |
//| arguments: no file, no network call, no global variable, no      |
//| clock. Compiled by the alerts service and the vectors script     |
//| only, never by the EA. Saved as UTF-8 with a byte order mark, as |
//| AlertText.mqh is. No trade calls (SPEC 1).                       |
//+------------------------------------------------------------------+
#ifndef AG_ALERT_LOCK_TEXT_MQH
#define AG_ALERT_LOCK_TEXT_MQH

#include <AccountGuardian/AlertText.mqh>

//--- the four Hebrew texts of the lock command (17.1), each matched whole
int AgTgLockHebrewCommands(string &out[])
  {
   ArrayResize(out, 4);
   out[0] = "נעל אותי";
   out[1] = "נעול";
   out[2] = "נעילה";
   out[3] = "נעל";
   return 4;
  }

//--- the lock card (L1), sent when a lock text is read
string AgTgLockTextCard(const AgTgCommon &c)
  {
   return AgTgMessage("🔒 נעילה ידנית מטלגרם", c, "👇 בחר לכמה זמן לנעול. בשלב הבא תתבקש לאשר");
  }

//--- the trades and orders the lock will close, a line of the review: a zero
//--- count is left out, a line of zeros with it (F6); at 1 the singular
string AgTgLockTextSweep(const long positions, const long pendings)
  {
   string closed  = "";
   string deleted = "";
   if(positions == 1)
      closed = "תיסגר עסקה פתוחה אחת";
   else if(positions > 1)
      closed = "ייסגרו " + (string)positions + " עסקאות פתוחות";
   if(pendings == 1)
      deleted = "תימחק הוראה ממתינה אחת";
   else if(pendings > 1)
      deleted = "יימחקו " + (string)pendings + " הוראות ממתינות";
   if(closed == "" && deleted == "")
      return "";
   if(closed == "")
      return "🧹 " + deleted;
   if(deleted == "")
      return "🧹 " + closed;
   return "🧹 " + closed + " ו" + deleted;
  }

//--- the notes of the review (L13): the server clock not moving, and the
//--- account already locked until the effective end the guardian reports
string AgTgLockTextFrozenNote() { return "⏸️ שעון השרת עומד. הנעילה תסתיים כשהשעון יזוז שוב"; }

string AgTgLockTextAlreadyNote(const datetime until)
  {
   return "🔒 החשבון כבר נעול עד " + AgTgStamp(until) + ". רק סוף מאוחר יותר מאריך את הנעילה";
  }

//--- the review of a choice: a duration (L2) or the next day (L3). length is
//--- the duration in seconds, end the end on the server clock, local_end the
//--- same end on the computer's clock; a note of L13 for each that applies,
//--- locked_until 0 when the account is not locked; armed shows the Lock
//--- line, else the line saying when the Lock button appears
string AgTgLockTextReview(const AgTgCommon &c, const int form, const long length, const datetime end,
                          const datetime local_end, const long positions, const long pendings,
                          const bool frozen, const datetime locked_until, const bool armed, const long arm_seconds)
  {
   string lines = "";
   if(form == AG_TGLOCK_FORM_DURATION)
      lines = "⌛ משך: " + AgTgDuration(length) + "\n⏳ נעול עד: בערך " + AgTgStamp(end) + ", לפי שעון השרת";
   else
      lines = "⌛ משך: עד תחילת היום הבא\n⏳ נעול עד: " + AgTgStamp(end) + " לפי שעון השרת";
   lines += "\n🖥️ במחשב: " + AgTgStamp(local_end);
   lines = AgTgAdd(lines, AgTgLockTextSweep(positions, pendings));
   lines += "\n❗ אי אפשר לבטל או לקצר את הנעילה";
   if(frozen)
      lines += "\n" + AgTgLockTextFrozenNote();
   if(locked_until > 0)
      lines += "\n" + AgTgLockTextAlreadyNote(locked_until);
   if(armed)
      lines += "\n🔒 לחץ נעל כדי לאשר";
   else
      lines += "\n⏱️ כפתור הנעילה יופיע בעוד " + AgHeSeconds(arm_seconds);
   return AgTgMessage("⚠️ אישור נעילה ידנית", c, lines);
  }

//--- sent, waiting for the guardian (L4)
string AgTgLockTextSent(const AgTgCommon &c, const long seconds)
  {
   return AgTgMessage("🕓 נעילה ידנית: נשלח לשומר", c, "🕓 ממתין לתשובת השומר, עד " + AgHeSeconds(seconds));
  }

//--- the verdicts: locked (L5), extended (L6)
string AgTgLockTextLocked(const AgTgCommon &c, const datetime end)
  {
   return AgTgMessage("🔒 נעילה ידנית: החשבון ננעל", c,
                      "⏳ נעול עד: " + AgTgStamp(end) + "\n❗ אי אפשר לבטל או לקצר את הנעילה");
  }

string AgTgLockTextExtended(const AgTgCommon &c, const datetime end)
  {
   return AgTgMessage("🔒 נעילה ידנית: הנעילה הוארכה", c,
                      "⏳ נעול עד: " + AgTgStamp(end) + "\n❗ אי אפשר לבטל או לקצר את הנעילה");
  }

//--- the reason a request was not taken, by its result code of 16.2 (L8)
string AgTgLockTextReason(const int code)
  {
   switch(code)
     {
      case 14: return "השומר לא במצב שמאפשר נעילה";
      case 16: return "רשומת הנעילה לא נטענה";
      case 13: return "רק סוף מאוחר מהנעילה הנוכחית מאריך אותה";
      case 11: return "הסוף עובר את תחילת היום הבא";
      case 12: return "מוקדם מדי";
      case 30: return "הבקשה הגיעה לשומר מאוחר מדי";
      case 32: return "היום התחלף בין האישור לנעילה";
      case 33: return "בקשה מהלוח במחשב נמצאת בטיפול";
     }
   return "הבקשה לא הובנה";   // 15, and any code outside 16.2
  }

//--- not locked, with its reason (L7)
string AgTgLockTextRefused(const AgTgCommon &c, const int code)
  {
   return AgTgMessage("❌ נעילה ידנית: החשבון לא ננעל", c, "🚫 הסיבה: " + AgTgLockTextReason(code));
  }

//--- no answer from the guardian within the wait (L9)
string AgTgLockTextNoAnswer(const AgTgCommon &c, const long seconds)
  {
   return AgTgMessage("❓ נעילה ידנית: אין תשובה מהשומר", c,
                      "⚠️ לא הגיעה תשובה תוך " + AgHeSeconds(seconds) + ". לא ידוע אם החשבון ננעל"
                      + "\n👀 שלח בדוק אותי כדי לראות את המצב");
  }

//--- the review timed out (L10)
string AgTgLockTextTimedOut(const AgTgCommon &c)
  {
   return AgTgMessage("⌛ נעילה ידנית: זמן האישור עבר", c, "🔓 לא ננעל דבר. שלח נעל כדי להתחיל מחדש");
  }

//--- why no card is offered, by its AG_TGLOCK_WHY_ code (L12)
string AgTgLockTextWhy(const int why)
  {
   switch(why)
     {
      case AG_TGLOCK_WHY_SYNCING:     return "השומר מסתנכרן. נסה שוב בעוד דקה";
      case AG_TGLOCK_WHY_SAFE_HALT:   return "השומר בעצירת בטיחות";
      case AG_TGLOCK_WHY_NOT_PRIVATE: return "נעילה מטלגרם עובדת רק בצ׳אט פרטי";
     }
   return "השומר לא פועל";
  }

//--- Manual Lockout not available now, with the reason (L11)
string AgTgLockTextNotAvailable(const AgTgCommon &c, const int why)
  {
   return AgTgMessage("🚫 נעילה ידנית לא זמינה עכשיו", c, "ℹ️ " + AgTgLockTextWhy(why));
  }

//--- the button labels (L14), by the action the button carries
string AgTgLockTextButton(const string action)
  {
   if(action == "15")
      return "⏱️ 15 דקות";
   if(action == "30")
      return "⏱️ 30 דקות";
   if(action == "60")
      return "⏱️ שעה";
   if(action == "EOD")
      return "🌙 עד תחילת היום הבא";
   if(action == "BACK")
      return "↩️ חזרה";
   return "🔒 נעל";
  }

//--- the short answers to a press (L15), by their AG_TGLOCK_ANSWER_ code
string AgTgLockTextAnswer(const int which)
  {
   if(which == AG_TGLOCK_ANSWER_CLOSED)
      return "⛔ ההודעה הזאת נסגרה. שלח נעל שוב";
   if(which == AG_TGLOCK_ANSWER_USED)
      return "⛔ הכפתור הזה כבר נלחץ";
   return "✅ נשלח לשומר";
  }

//--- a press made while the service was not running (L16), once per start
string AgTgLockTextOldPress(const AgTgCommon &c)
  {
   return AgTgMessage("⚠️ נעילה ידנית: לחיצה ישנה", c, "🔓 כפתור נלחץ כששירות ההתראות לא פעל. לא ננעל דבר");
  }

#endif // AG_ALERT_LOCK_TEXT_MQH
