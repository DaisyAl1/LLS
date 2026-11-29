import type { Config } from 'tailwindcss';

// Colors come from the Lavanderia logo: blue #007EAB, green #4FAD49.
// Every value is a CSS variable so light and dark mode share one set of names.
const config: Config = {
  content: ['./app/**/*.{ts,tsx}', './components/**/*.{ts,tsx}'],
  theme: {
    extend: {
      colors: {
        bg: 'var(--bg)', surface: 'var(--surface)', surface2: 'var(--surface2)', hover: 'var(--hover)',
        line: 'var(--line)', line2: 'var(--line2)',
        ink: 'var(--ink)', ink2: 'var(--ink2)', ink3: 'var(--ink3)',
        brand: 'var(--brand)', 'brand-deep': 'var(--brand-deep)', 'brand-soft': 'var(--brand-soft)', 'brand-ink': 'var(--brand-ink)',
        accent: 'var(--accent)', 'accent-soft': 'var(--accent-soft)',
        ok: 'var(--ok)', 'ok-soft': 'var(--ok-soft)', warn: 'var(--warn)', 'warn-soft': 'var(--warn-soft)',
        bad: 'var(--bad)', 'bad-soft': 'var(--bad-soft)', blue: 'var(--blue)', 'blue-soft': 'var(--blue-soft)',
        orange: 'var(--orange)', 'orange-soft': 'var(--orange-soft)', violet: 'var(--violet)', 'violet-soft': 'var(--violet-soft)',
        'grey-soft': 'var(--grey-soft)',
      },
      borderRadius: { card: '14px', ctl: '10px', modal: '18px' },
      boxShadow: { sm2: 'var(--shadow-sm)', card: 'var(--shadow)', lg2: 'var(--shadow-lg)' },
      fontFamily: { sans: ['var(--font-sans)', 'ui-sans-serif', 'system-ui', 'sans-serif'] },
    },
  },
  plugins: [],
};
export default config;
