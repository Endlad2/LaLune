import { defineConfig } from 'astro/config';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig({
  site: 'https://endlad2.github.io',
  base: '/LaLune',
  vite: { plugins: [tailwindcss()] },
});
