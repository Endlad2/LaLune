import { defineConfig } from 'astro/config';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig({
  site: 'https://la-lune.site',
  vite: { plugins: [tailwindcss()] },
});
