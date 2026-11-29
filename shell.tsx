'use client';

import Image from 'next/image';
import Link from 'next/link';
import { usePathname, useRouter, useSearchParams } from 'next/navigation';
import { useState } from 'react';
import { NAV, ROLE_LABEL, type Branch, type Profile } from '@/lib/types';

const TITLE: Record<string, [string, string]> = {
  dashboard: ['Dashboard', ''],
  pos: ['New order', 'Create an order and take payment'],
  orders: ['Orders', 'Every order from drop-off to release'],
  receivables: ['Balances to collect', 'Unpaid and partly paid orders'],
  production: ['Production', 'Loads, machines and what’s ready'],
  delivery: ['Pickup & delivery', 'Schedule runs and follow every rider'],
  shift: ['My shift', 'Your cash drawer and end-of-shift count'],
  customers: ['Customers', 'Records, history and loyalty'],
  reports: ['Reports', 'Built from your transactions — nothing typed by hand'],
};

const GROUPS: [string, string[]][] = [
  ['Overview', ['dashboard']],
  ['Front desk', ['pos', 'orders', 'receivables', 'customers']],
  ['Operations', ['production', 'delivery', 'shift']],
  ['Insights', ['reports']],
];

export default function Shell({ profile, branches, children }: {
  profile: Profile; branches: Branch[]; children: React.ReactNode;
}) {
  const path = usePathname();
  const router = useRouter();
  const params = useSearchParams();
  const [navOpen, setNavOpen] = useState(false);

  const allowed = NAV[profile.role];
  const view = allowed.find((v) => path.startsWith('/' + v)) ?? allowed[0];
  const [title, sub] = TITLE[view] ?? ['Lavanderia', ''];
  const branchId = params.get('branch') ?? branches[0]?.id ?? '';
  const initials = profile.full_name.split(/\s+/).filter(Boolean).slice(0, 2).map((w) => w[0]?.toUpperCase()).join('');

  function switchBranch(id: string) {
    const q = new URLSearchParams(Array.from(params.entries()));
    q.set('branch', id);
    router.push(`${path}?${q.toString()}`);
  }

  return (
    <div className="grid min-h-screen md:grid-cols-[252px_minmax(0,1fr)]">
      {navOpen && <button aria-label="Close menu" onClick={() => setNavOpen(false)} className="fixed inset-0 z-[55] bg-black/40 md:hidden" />}

      <aside className={`${navOpen ? 'translate-x-0' : '-translate-x-full'} fixed inset-y-0 left-0 z-[60] flex w-[272px] flex-col overflow-auto border-r border-line bg-surface p-3 pt-4 transition-transform md:sticky md:top-0 md:h-screen md:w-auto md:translate-x-0`}>
        <div className="flex items-center gap-2.5 px-2 pb-4">
          <span className="grid h-10 w-10 flex-none place-items-center rounded-[11px] border border-line bg-white p-[3px]">
            <Image src="/icon-192.png" alt="" width={40} height={40} className="h-full w-full object-contain" />
          </span>
          <span className="min-w-0">
            <b className="block truncate text-[0.92rem] font-bold leading-tight">Lavanderia Laundry Services</b>
            <small className="text-[0.76rem] text-ink3">Laundry management</small>
          </span>
        </div>

        <nav aria-label="Main">
          {GROUPS.map(([group, views]) => {
            const items = views.filter((v) => allowed.includes(v));
            if (!items.length) return null;
            return (
              <div key={group} className="mb-2.5">
                <span className="block px-3 pb-1 pt-2 text-[0.74rem] font-semibold text-ink3">{group}</span>
                {items.map((v) => (
                  <Link key={v} href={`/${v}${branchId ? `?branch=${branchId}` : ''}`} onClick={() => setNavOpen(false)}
                    aria-current={v === view ? 'page' : undefined}
                    className={`my-px flex items-center gap-2.5 rounded-[9px] px-3 py-2 text-[0.92rem] ${
                      v === view ? 'bg-brand-soft font-semibold text-brand-deep shadow-[inset_3px_0_0_var(--accent)]' : 'text-ink2 hover:bg-hover hover:text-ink'}`}>
                    {TITLE[v]?.[0] ?? v}
                  </Link>
                ))}
              </div>
            );
          })}
        </nav>

        <div className="mt-auto flex items-center gap-2.5 border-t border-line px-2 pb-1 pt-3">
          <span className="grid h-9 w-9 flex-none place-items-center rounded-full bg-brand-soft text-[0.82rem] font-bold text-brand-deep">{initials}</span>
          <span className="min-w-0 flex-1">
            <b className="block truncate text-[0.86rem]">{profile.full_name}</b>
            <small className="text-[0.76rem] text-ink3">{ROLE_LABEL[profile.role]}</small>
          </span>
          <form action="/auth/signout" method="post"><button className="btn btn-sm">Sign out</button></form>
        </div>
      </aside>

      <div className="flex min-w-0 flex-col">
        <header className="sticky top-0 z-[15] flex min-h-[68px] flex-wrap items-center gap-3 border-b border-line bg-bg/90 px-4 py-2.5 backdrop-blur md:px-7">
          <button className="btn btn-sm md:hidden" onClick={() => setNavOpen(true)} aria-label="Open menu">☰</button>
          <div className="mr-auto min-w-0">
            <h1 className="text-[1.15rem] font-bold tracking-tight">{title}</h1>
            {sub && <p className="mt-0.5 hidden text-[0.82rem] text-ink3 sm:block">{sub}</p>}
          </div>
          {branches.length > 1 && (
            <select aria-label="Branch" className="input w-auto min-w-[130px] font-semibold" value={branchId} onChange={(e) => switchBranch(e.target.value)}>
              {branches.map((b) => <option key={b.id} value={b.id}>{b.name}</option>)}
            </select>
          )}
        </header>
        <main className="w-full max-w-[1480px] px-4 pb-10 pt-5 md:px-7">{children}</main>
      </div>
    </div>
  );
}
