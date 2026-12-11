const { mkdtempSync, mkdirSync, copyFileSync, cpSync, rmSync, existsSync } = require('node:fs');
const os = require('node:os');
const path = require('node:path');

// Mac: app universal (Intel x86_64 + Apple Silicon arm64). Sem identidade, a
// assinatura é ad-hoc para testes locais; com BRONZE_MAC_SIGN_IDENTITY
// (Developer ID Application) o app sai com hardened runtime, pronto para o PKG
// notarizado.
const productName = 'Bronze Sampler Converter';

async function run() {
  const win = process.platform === 'win32' && process.arch === 'x64';
  const mac = process.platform === 'darwin';
  if (!win && !mac) throw new Error('Compile em um PC Windows x64 ou em um Mac.');

  const root = path.resolve(__dirname, '..');
  const nativeBuild = path.join(root, 'build', win ? 'windows' : 'macos',
    'BronzeConverter_artefacts', 'Release');
  const binary = win ? 'Bronze Converter.exe' : 'Bronze Converter';
  const input = win ? path.join(nativeBuild, binary)
    : path.join(nativeBuild, 'Bronze Converter.app', 'Contents', 'MacOS', binary);
  if (!existsSync(input)) throw new Error('Compile o motor nativo em Release antes de empacotar a interface.');

  const identity = process.env.BRONZE_MAC_SIGN_IDENTITY || '-';
  const keychain = process.env.BRONZE_MAC_KEYCHAIN || undefined;
  const entitlements = path.join(__dirname, 'entitlements.mac.plist');

  const temporaryRoot = path.resolve(os.tmpdir());
  const scratch = mkdtempSync(path.join(temporaryRoot, 'bronze-package-'));
  const resource = path.join(scratch, 'native');
  try {
    mkdirSync(resource);
    // Mac: o motor vai com o .app inteiro (Info.plist e bundle id). Plugins como
    // o Kontakt leem o bundle do host e travam com um executável solto.
    if (mac) cpSync(path.join(nativeBuild, 'Bronze Converter.app'), path.join(resource, 'Bronze Converter.app'),
      { recursive: true, verbatimSymlinks: true });
    else copyFileSync(input, path.join(resource, binary));
    const { packager } = await import('@electron/packager');
    const outputs = await packager({
      dir: __dirname,
      name: productName,
      executableName: productName,
      appBundleId: 'com.hookdeveloper.bronzesamplerconverter',
      appCategoryType: 'public.app-category.music',
      // Ícone do Bronze Keys com o selo CONVERTER (.icns no Mac, .ico no Windows).
      icon: path.join(__dirname, 'icons', 'icon'),
      platform: process.platform,
      arch: mac ? 'universal' : process.arch,
      out: process.argv[2] ? path.resolve(process.argv[2]) : path.join(root, 'out', 'Electron'),
      overwrite: true,
      prune: false,
      asar: true,
      ignore: [/\/node_modules(?:\/|$)/, /\/package-lock\.json$/, /\/package\.cjs$/, /\/entitlements\.mac\.plist$/, /\/icons(?:\/|$)/],
      extraResource: [resource],
      ...(mac ? {
        extendInfo: { LSMinimumSystemVersion: '12.0' },
        osxSign: {
          identity,
          identityValidation: identity !== '-',
          ...(keychain ? { keychain } : {}),
          // O motor nativo carrega VST3 e Audio Units de outros fabricantes:
          // precisa de disable-library-validation no hardened runtime.
          optionsForFile: () => ({
            hardenedRuntime: identity !== '-',
            entitlements
          })
        }
      } : {})
    });
    console.log(outputs.join('\n'));
  } finally {
    const relative = path.relative(temporaryRoot, scratch);
    if (/^bronze-package-[^/\\]+$/.test(relative))
      rmSync(scratch, { recursive: true, force: true });
  }
}

run().catch(error => { console.error(error.message); process.exitCode = 1; });
