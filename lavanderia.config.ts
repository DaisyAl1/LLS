// ============================================================
//  PASTE YOUR TWO SUPABASE VALUES HERE, THEN SAVE.
//  Supabase → your project → Settings (gear) → API
//    • Project URL          → SUPABASE_URL below
//    • anon / public key    → SUPABASE_ANON_KEY below
//
//  Never paste the "service_role" key. That one is secret.
//  The anon key is meant to be public: it is sent to every
//  browser that opens the app, and the database's own security
//  rules decide what each signed-in person may see.
// ============================================================

export const SUPABASE_URL = 'https://PASTE-YOUR-PROJECT.supabase.co';

export const SUPABASE_ANON_KEY = 'PASTE-YOUR-ANON-KEY';

// ------------------------------------------------------------
// Nothing below needs editing. Environment variables, if you
// ever set them in Vercel, win over the values above.
// ------------------------------------------------------------
export const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL || SUPABASE_URL;
export const supabaseAnonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY || SUPABASE_ANON_KEY;

export const isConfigured =
  supabaseUrl.startsWith('http') &&
  !supabaseUrl.includes('PASTE-YOUR') &&
  supabaseAnonKey.length > 20 &&
  !supabaseAnonKey.includes('PASTE-YOUR');
