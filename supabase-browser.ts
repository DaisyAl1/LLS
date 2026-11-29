import { createBrowserClient } from '@supabase/ssr';

/** Supabase for client components. Safe to import from 'use client' files. */
export const browserClient = () =>
  createBrowserClient(process.env.NEXT_PUBLIC_SUPABASE_URL!, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!);
