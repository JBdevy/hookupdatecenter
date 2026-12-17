# Bronze Converter

Sampleador de instrumentos virtuais com interface Electron e motor de áudio nativo. O Bronze captura notas e camadas de velocity em WAV, SoundFont 2 ou nos dois formatos.

| Plataforma | Plugins nativos |
| --- | --- |
| Windows 10 e 11 x64 | VST2 `.dll` e VST3 `.vst3` x64 |
| macOS 12 ou posterior, Intel e Apple Silicon (universal) | VST3 `.vst3` e Audio Unit (AUv2 `.component` e AUv3) |

## Capturar e exportar

1. Arraste um plugin para a janela ou use **Procurar**. No Windows, use **Pasta VST3** para pacotes que aparecem como diretório. Abra **Editor do plugin** para escolher o timbre.
2. Em **Captura MIDI**, defina a faixa, a taxa de áudio, a duração da nota e a cauda. Use **Capturar em tempo real** para instrumentos que leem amostras do disco durante a reprodução.
3. Em **Abrir mapa MIDI**, marque as notas e configure as zonas. Clique em **Capturar**. Use **Ouvir**, **Buscar loop** ou arraste os marcadores na forma de onda. Também é possível digitar os pontos em frames.
4. Escolha o destino, o nome e o formato. O Bronze cria uma subpasta para o banco. Os WAVs têm PCM de 16 bits e preservam o loop no bloco `smpl`. O SF2 guarda as zonas, as camadas e os pontos de loop.

## Mapa MIDI

A janela do Bronze Sampler Converter tem área útil de 1226 × 526 e exibe 88 teclas de A-1 a C7. O eixo vertical representa a velocity.

- **Gain** ajusta o nível da saída do instrumento e o nível gravado. O medidor estéreo mostra os picos em dBFS.
- **Hold** e **Release** definem a duração máxima de cada WAV no modo Default. Se o áudio ficar abaixo de −96 dBFS por 100 ms depois do ataque, a gravação termina no último frame acima desse nível. O tamanho estimado usa a duração máxima, as zonas, as camadas, a taxa de áudio, os canais e o formato selecionado.
- **Salvar .Bz** guarda as zonas, as camadas e os ajustes de captura. **Importar .Bz** restaura essa configuração.
- **Map NKI** copia as notas raiz e os limites de tecla e velocity de um instrumento Kontakt com exatamente um grupo. Clique nas teclas para marcar ou desmarcar notas raiz e arraste as bordas para ajustar os limites. Use **Salvar .Bz** para guardar o mapa editado.
- **Clique esquerdo** alterna a marcação de uma nota raiz. A primeira preenche toda a faixa de captura. As próximas dividem a faixa no meio do intervalo entre as notas vizinhas.
- **Clique direito** toca a nota sem mudar o mapa. Quanto mais perto da base da tecla, maior a velocity.
- **Arraste com o botão esquerdo** no teclado para marcar uma faixa a partir de uma tecla desmarcada ou desmarcá-la a partir de uma tecla marcada.
- Arraste com o botão esquerdo na grade. Cada faixa de velocity que o retângulo cruza é selecionada.
- Mapas novos têm oito camadas de velocity. Ao arrastar a borda de uma camada selecionada, as bordas correspondentes da seleção se movem juntas.
- Arraste a **borda lateral** para encurtar ou estender a zona. Também é possível deixar espaço entre duas zonas.
- Puxe a **borda superior** para baixo para criar uma camada de velocity. Arraste qualquer ponto da linha horizontal entre as camadas para ajustar a divisão. Para unir divisões, arraste uma linha sobre a vizinha. Arraste até o topo da grade para remover uma divisão.

## Compilar e empacotar

Requisitos comuns de compilação são CMake 3.22 ou posterior e Node.js 22.12 ou posterior.

### Windows x64

No PowerShell, com Visual Studio 2022 e ferramentas de C++:

```powershell
cmake -S . -B build/windows -G "Visual Studio 17 2022" -A x64
cmake --build build/windows --config Release
cd Desktop
npm ci
npm run package
```

Abra `out/Electron/Bronze Converter-win32-x64/Bronze Converter.exe`. A revisão local está em `out/Electron Amarelo Transparente/Bronze Converter-win32-x64/Bronze Converter.exe`. Mantenha os arquivos de cada pacote juntos na mesma pasta.

### macOS (universal: Intel e Apple Silicon)

No Terminal do Mac, com o Xcode:

```sh
cmake -S . -B build/macos -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release
cmake --build build/macos --config Release -j 8
cd Desktop
npm ci
npm run package
```

O app universal fica em `out/Electron/Bronze Sampler Converter-darwin-universal/Bronze Sampler Converter.app`. Sem identidade, a assinatura é ad-hoc. Com `BRONZE_MAC_SIGN_IDENTITY` (Developer ID Application), ele sai com hardened runtime para o PKG notarizado. No Mac, **Abrir plugin** abre VST3 ou AU por arquivo e lista os Audio Units instalados, inclusive AUv3.

### Release (GitHub)

`ci/bronze-converter-release.yml` vai para `.github/workflows/` do repositório da Hook Center, com este código na pasta `Bronze Converter/`. A tag `bronze-converter-v<versão>` gera o PKG universal notarizado e o instalador EXE (Inno Setup, `ci/installer.iss`) e publica os dois no Release "Bronze Sampler Converter".

## Referências

- [Extreme Sample Converter](https://www.extranslator.com/)
- [Electron](https://www.electronjs.org/)
- [JUCE](https://github.com/juce-framework/JUCE)
- [Interface de compatibilidade VST2](https://github.com/Xaymar/vst2sdk)
- [Especificação SoundFont](https://musescore.org/sites/musescore.org/files/2023-01/sfspec24.pdf)
