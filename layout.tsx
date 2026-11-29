import { redirect } from 'next/navigation';
import { serverClient } from '@/lib/supabase-server';
import type { Branch, Profile } from '@/lib/types';
import Shell from './shell';

/** Loads who is signed in and which branches they may see, then draws the shell. */
export default async function AppLayout({ children }: { children: React.ReactNode }) {
  const supabase = await serverClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) redirect('/login');

  const { data: profile } = await supabase
    .from('profiles').select('id, full_name, role, active').eq('id', user.id).single<Profile>();

  if (!profile?.active) {
    return (
      <main className="grid min-h-screen place-items-center p-5">
        <div className="card max-w-[440px] text-center">
          <h1 className="mb-2 text-lg font-bold">This account isn&apos;t active yet</h1>
          <p className="text-ink2">Ask the owner to switch it on in Settings → Users &amp; PINs.</p>
          <form action="/auth/signout" method="post" className="mt-4">
            <button className="btn">Sign out</button>
          </form>
        </div>
      </main>
    );
  }

  const { data: branches } = await supabase
    .from('branches').select('id, code, name, address').eq('active', true).order('name').returns<Branch[]>();

  return <Shell profile={profile} branches={branches ?? []}>{children}</Shell>;
}
