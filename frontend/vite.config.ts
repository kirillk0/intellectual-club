import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

import vue from '@vitejs/plugin-vue';
import svgLoader from 'vite-svg-loader';
import pdfjsPackage from 'pdfjs-dist/package.json';
import {
  defineConfig,
  type OutputBundle,
  type PluginOption,
} from 'vite';
import {
  buildPwaBundleDescriptor,
  validateCriticalEntry,
} from './scripts/pwa-bundle-graph.mjs';
import { finalizePwaManifest } from './scripts/finalize-pwa-manifest.mjs';

type CodeVersion = {
  commit_timestamp: string;
  commit_sha: string;
  dirty: boolean;
  label: string;
};

const buildCodeVersion = (): CodeVersion => {
  const buildTimestamp = new Date().toISOString();

  return {
    commit_timestamp: buildTimestamp,
    commit_sha: '',
    dirty: false,
    label: buildTimestamp,
  };
};

const codeVersionPlugin = (codeVersion: CodeVersion): PluginOption => ({
  name: 'code-version',
  generateBundle() {
    this.emitFile({
      type: 'asset',
      fileName: 'code-version.json',
      source: `${JSON.stringify(codeVersion, null, 2)}\n`,
    });
  },
});

const pwaBundleDescriptorPlugin = (
  finalizeDevelopmentManifest: boolean
): PluginOption => ({
  name: 'pwa-bundle-descriptor',
  generateBundle(_options, bundle: OutputBundle) {
    let descriptor;

    try {
      descriptor = buildPwaBundleDescriptor(bundle);
    } catch (error) {
      this.error(error instanceof Error ? error.message : String(error));
      return;
    }

    this.emitFile({
      type: 'asset',
      fileName: 'pwa-bundle-descriptor.json',
      source: `${JSON.stringify(descriptor, null, 2)}\n`,
    });
  },
  writeBundle() {
    if (!finalizeDevelopmentManifest) return;
    finalizePwaManifest({ mode: 'dev' });
  },
});

// PDF.js requests these files by their original names when a document needs them.
const pdfResourcesPlugin = (): PluginOption => ({
  name: 'pdf-rendering-resources',
  generateBundle() {
    const root = path.dirname(createRequire(import.meta.url).resolve('pdfjs-dist/package.json'));
    for (const dir of ['cmaps', 'standard_fonts', 'wasm', 'iccs']) {
      for (const file of fs.readdirSync(path.join(root, dir))) {
        if (file.startsWith('quickjs-') || file.includes('QUICKJS')) continue;
        this.emitFile({
          type: 'asset',
          fileName: `pdfjs/${pdfjsPackage.version}/${dir}/${file}`,
          source: fs.readFileSync(path.join(root, dir, file)),
        });
      }
    }
  },
});

const criticalEntryBudgetPlugin = (): PluginOption => ({
  name: 'critical-entry-budget',
  generateBundle(_options, bundle: OutputBundle) {
    try {
      validateCriticalEntry(bundle);
    } catch (error) {
      this.error(error instanceof Error ? error.message : String(error));
    }
  },
});

export default defineConfig(({ mode }) => {
  const isProd = mode === 'production';
  const codeVersion = buildCodeVersion();
  const spaAssetsDir = path.resolve(__dirname, '../server/priv/static/assets');
  const spaGeneratedPaths = [
    path.join(spaAssetsDir, 'assets'),
    path.join(spaAssetsDir, 'pdfjs'),
    path.join(spaAssetsDir, 'code-version.json'),
    path.join(spaAssetsDir, 'pwa-bundle-descriptor.json'),
    path.join(spaAssetsDir, 'pwa-precache-manifest.js'),
    path.join(spaAssetsDir, 'css/spa.css'),
    path.join(spaAssetsDir, 'css/spa.css.gz'),
    path.join(spaAssetsDir, 'css/spa.css.map'),
    path.join(spaAssetsDir, 'js/spa.js'),
    path.join(spaAssetsDir, 'js/spa.js.gz'),
    path.join(spaAssetsDir, 'js/spa.js.map'),
    path.join(spaAssetsDir, 'js/chunks'),
    path.join(spaAssetsDir, 'temml.min.js'),
    path.join(spaAssetsDir, 'temml.min.js.gz'),
  ];

  return {
    plugins: [
      {
        name: 'clean-spa-output',
        buildStart() {
          for (const outputPath of spaGeneratedPaths) {
            fs.rmSync(outputPath, { force: true, recursive: true });
          }
        },
      },
      vue(),
      pdfResourcesPlugin(),
      svgLoader({ defaultImport: 'component' }),
      codeVersionPlugin(codeVersion),
      pwaBundleDescriptorPlugin(mode === 'development'),
      criticalEntryBudgetPlugin(),
    ],
    resolve: {
      alias: {
        '@': path.resolve(__dirname, 'src'),
      },
    },
    define: {
      'process.env.NODE_ENV': JSON.stringify(isProd ? 'production' : 'development'),
      __CODE_VERSION__: JSON.stringify(codeVersion),
      __VUE_OPTIONS_API__: true,
      __VUE_PROD_DEVTOOLS__: false,
    },
    build: {
      outDir: path.resolve(__dirname, '../server/priv/static/assets'),
      emptyOutDir: false,
      sourcemap: !isProd,
      cssCodeSplit: false,
      lib: {
        entry: path.resolve(__dirname, 'src/main.ts'),
        formats: ['es'],
        fileName: () => 'js/spa.js',
      },
      rollupOptions: {
        output: {
          chunkFileNames: 'js/chunks/[name]-[hash].js',
          assetFileNames: (assetInfo) => {
            if (assetInfo.name?.endsWith('.css')) return 'css/spa.css';
            if (assetInfo.name === 'temml.min.js') return '[name][extname]';
            if (assetInfo.name === 'pdf.worker.min.mjs') return 'js/chunks/pdf.worker-[hash].js';
            if (assetInfo.name === 'pdf.renderer.min.mjs') return 'js/chunks/pdf.renderer-[hash].js';
            return 'assets/[name][extname]';
          },
        },
      },
    },
    esbuild: {
      target: 'es2022',
    },
  };
});
