# Sektora — limpeza de desenvolvimento e IA

Validação local em 26/12/2026 no checkout Radix, branch `main`, base `912a4e4`. Mantidos os ajustes anteriores em CleanView, CleanModel, Localizable, CleanReclaimEstimateTests e CleanTests sobre o espaço recuperável de cópias APFS. Não houve limpeza de dados reais, alteração do Orca, instalação, publicação ou alteração do login. Os valores abaixo pertencem aos testes.

## Proteções e regressões

| Risco reproduzido antes da expansão | Correção e prova |
| --- | --- |
| Pastas mistas do Gemini e Hermes e VM do Claude na seleção, mesmo com a ferramenta fechada | A primeira regressão `mixedCachesAndClosedVMNeverReachRemoval` falhou em sete verificações. A classificação atual separa dados protegidos, incerteza, revisão e ações permitidas. Seleções antigas e chamadas diretas sobre os alvos protegidos resultam em zero movimentos. A seleção de um cache válido continua funcionando. |
| Remoção do pai de dados protegidos, pacote ou VM | Duas falhas iniciais na operação direta. A prévia percorre metadados por descritores e verifica a árvore, diretório pai, volume e identidade. Links externos, falhas de leitura, modelo personalizado, arquivo em uso ou mudança de destino impedem a ação. Ações manuais continuam disponíveis em arquivos pessoais fora dessas áreas. |
| Git indisponível, dependência versionada e artefatos mistos | Quatro verificações iniciais falharam. O estado inconclusivo bloqueia. Há testes de repositório aninhado, submódulo, worktree temporária real, vínculo rompido, arquivo versionado e falso artefato com a extensão correta. |
| Comando forjado e trava ausente ou simbólica | Oito falhas iniciais, incluindo chamadas indevidas ao executor falso. A prévia fixa a instalação, a ação e o destino autorizado. Um volume ausente ou trocado, um roteador, uma trava inconclusiva e um processo iniciado entre itens são casos de veto. |
| Lixeira, snapshots, automação e registro | A Limpeza admite uma entrada revisada da Lixeira por vez. A data de um snapshot do Time Machine não identifica um volume de maneira inequívoca, então ele fica para inspeção. A rotina pré-existente de cópias do navegador exige a raiz do sistema e uma cópia compatível. Nenhum agendamento de IA foi adicionado. O registro local usa contagens e resultados, sem nomes de arquivos ou conteúdo, e recusa links físicos ou simbólicos. |

O marco de segurança passou **194 testes em 22 suítes** em 22,162 s, com build Debug concluído antes da expansão. Os registros locais ficam em `.build/validation/`. Os nomes dos primeiros registros são `01-red.log`, `fs-red.log`, `git-red.log`, `native-red.log`, `08-gate.log` e `security-app2.log`. Os arquivos dessa pasta são evidências locais ignoradas pelo Git.

### Cancelamento durante a revalidação

A revisão final encontrou uma diferença na contagem quando o cancelamento chegava durante a verificação de uso de um arquivo. No teste com dois itens, um deles aparecia como bloqueado. Após a correção, os dois ficaram como interrompidos, com zero chamadas ao executor. O registro agora distingue prévia ou atividade, política ou processo, identidade ou volume, escopo de projeto, revisão individual e seleção repetida ou sem prévia. A regressão falhou em duas verificações antes da correção (`cancel-red.log`) e a rodada focada passou em 39 testes de seis suítes depois dela (`cancel-green.log`). A suíte completa e o build foram repetidos após essa correção.

### Projetos e prevenção

A inclusão de `~/orca` exige escolha explícita em Developer Folders. O inventário separa projetos e worktrees. Antes de autorizar um recorte, o Sektora consulta o índice Git, a árvore de HEAD e o [estado local](https://git-scm.com/docs/git-status), confere o vínculo da worktree e repete a verificação na execução. O teste de regressão inicial registrou quatro falhas. Depois da correção, uma dependência versionada e um arquivo de um repositório em Downloads ficaram bloqueados até na chamada direta à Lixeira simulada. Uma árvore sintética de 3.000 arquivos em raízes sobrepostas levou 0,485 s para ser examinada em Debug, sem contar a criação dos arquivos (`stage2-mount.log`). O tempo em volumes reais pode variar.

A revisão de SwiftPM e Xcode restringe a ação a estruturas conhecidas de caches, índices e intermediários, com validação de assinaturas e conteúdo. Checkouts, produtos finais, formatos desconhecidos, links, cobertura incompleta e Git inconclusivo impedem a ação sobre o candidato. Projetos com alterações locais exigem revisão individual dos recortes comprovados. Para `node_modules`, a autorização individual se limita a cópias locais do npm com manifesto e lockfile v3 correspondentes, sem scripts ou links, e comparação integral dos arquivos com a origem preservada em `packages/`. Instalações de registro, ambientes personalizados e cópias que excedem o orçamento da comparação ficam para inspeção.

O diagnóstico mantém até 9.216 amostras de capacidade por disco, com limite de 90 dias. O teste gravou e reabriu 8.641 amostras, do início ao fim de 30 dias em intervalos de cinco minutos. Os alertas simulados de 25 e 10 GB dispararam uma vez em cada nível, inclusive após reiniciar o modelo, e rearmaram após recuperação. O histórico de pastas guarda a primeira e a última medição diária por até 35 dias. A cada ciclo, o leitor processa uma raiz aprovada em lotes de até 15.000 entradas ou aproximadamente 400 ms, retomando no ciclo seguinte. Após terminar a raiz, aguarda seis horas ou uma limpeza. O crescimento mostra a diferença entre medições disponíveis, separado do tamanho atual de arquivos criados nos últimos sete dias e da variação do espaço livre. A primeira leitura, lacunas, desconexões e cobertura parcial limitam a comparação. A origem permanece desconhecida sem evidência de autoria.

## Ferramentas e volumes

A descoberta distingue os caminhos padrão, os de Antigravity e Hermes, a alternativa local do Orca e uma pasta externa chamada `orca-caches` ou sua pasta pai cadastrada em Developer Folders. Não é preciso alterar o Orca. Os destinos do [npm e do npx](https://docs.npmjs.com/cli/v11/commands/npm-cache/) são tratados separadamente. A ausência do externo nunca autoriza o uso da alternativa interna.

| Ferramenta | Alcance habilitado |
| --- | --- |
| uv | Instalação nativa Homebrew 0.13.x reconhecida, com recibo, estrutura compatível e trava verificável. A [poda do uv](https://docs.astral.sh/uv/concepts/cache/#clearing-the-cache) é a estimativa padrão. Limpeza integral exige confirmação separada. Ambientes compartilhados podem precisar de reinstalação. |
| npm e npx | Node 22, 24, 25 ou 26 do Homebrew com npm 11, entrada e definição do comando reconhecidas, executando Node com o caminho resolvido do CLI. A operação integral se limita a `_cacache` ou `_npx` conforme a ação. |
| pnpm, Homebrew e Docker/OrbStack | Inspeção. Não há prova suficiente de que a ação atingiria apenas o armazenamento mostrado. As imagens de VM e os bancos não entram no ganho elegível. |

O valor alocado, a recuperação física estimada da seleção, a recuperação imediata estimada, as pendências na Lixeira e a variação observada têm significados diferentes. O índice considera sobreposições, blocos privados, clones APFS, hard links, arquivos esparsos e medições incompletas. A variação observada pode ser negativa e incluir atividade de outros processos. O alerta mostra quanto falta para alcançar o limiar depois das ações imediatas estimadas. As sugestões de arquivamento permitem localizar mídias e possíveis entregas para revisão humana. O app não infere se o trabalho terminou.

## Evidência da interface

Foram abertas duas sessões sucessivas pelo caminho absoluto de `.build/xcode-derived-data/Build/Products/Debug/Sektora.app`, uma por vez, com diretórios temporários diferentes. O ponto de entrada Debug isolado não cria o AppModel do usuário, o atualizador, o agendamento de cópias ou a manutenção da pasta de treinamento. As telas recebem executores inertes e um domínio temporário de preferências. As duas sessões foram encerradas. As últimas mudanças de registro e contagem de cancelamentos foram validadas em testes automatizados após as sessões manuais. Os registros locais `ui-process-first.log` e `ui-process.log` identificam o executável e o isolamento. As evidências abaixo registram o que foi observado na árvore de acessibilidade e na janela, sem dados pessoais.

| Interação | Resultado observado |
| --- | --- |
| Limpeza | SSD simulado com 9 GB livres, 16 GB faltantes arredondados, 4 KB de recuperação imediata estimada. A cópia de Chrome selecionada mostrou 4 KB e abriu uma confirmação da Lixeira. Cancelar preservou a seleção. A imagem `data.img.raw` apareceu protegida, sem comando. |
| Antigravity | Poda de 4 KB e alternativa integral de 12 KB. As confirmações mostraram `cache prune` ou `cache clean`, o executável fictício, `UV_CACHE_DIR`, a possibilidade de reinstalação e a irreversibilidade. Ambas foram canceladas. |
| Uso de IA | “Select all caches” marcou apenas o Code Cache de 4 KB do Claude. A VM e as duas pastas mistas permaneceram protegidas. |
| Pastas de desenvolvimento e Projetos | Adicionar a sugestão do Orca preservou Sample, desabilitou a sugestão repetida e exibiu ambas as raízes em Projetos. A descoberta mostrou quatro grupos, uma referência Git quebrada e um projeto sem Git. A revisão de Sample abriu apenas esse projeto e bloqueou `node_modules`. |
| Arquivos grandes | Vídeo simulado de 600 MB com 100 MB estimados. A imagem `rootfs.img` não podia ser marcada. Mudar o filtro para 1 GiB ocultou o vídeo e desabilitou a ação. |
| Diagnóstico | O SSD fictício de 9 GB apareceu em nível crítico, sem referência anterior. A janela de 30 dias foi selecionada e o ajuste crítico foi alterado de 10 para 11 e de volta para 10 GB no perfil temporário. |

## Validação e reprodução

- A suíte final de `swift test` registrou 1.515 testes em 129 suítes em 19,996 s. Foram 1.477 aprovados, 38 ignorados e zero falhas. Os ignorados incluem benchmarks opcionais e testes dependentes de características do sistema de arquivos. Na recompilação anterior, o compilador apontou avisos preexistentes em `CleanTreeWalkerTests.swift:198` e `FolderRefreshControllerTests.swift:97`. O catálogo foi validado em en, de, es, fr, it, ja, ru e zh-Hans.
- O build Debug do scheme `Radix` terminou com `** BUILD SUCCEEDED **` e produziu `.build/xcode-derived-data/Build/Products/Debug/Sektora.app`. O Xcode selecionou arm64 entre os dois destinos do Mac e avisou que a extração de metadados do App Intents foi pulada por ausência dessa dependência. A verificação `git diff --check` passou. Os arquivos novos também foram verificados separadamente.
- A medição isolada de 10 mil arquivos fictícios em Debug levou cerca de 67 ms para ler a árvore, 26 ms para estimar a seleção com índice pronto, 117 ms para a prévia e 121 ms para a revalidação com atividade simulada. As três provas de paginação com 8.123 itens e uma com cinco itens completaram em 3,036 s na rodada focada após retirar trabalho repetido. Os tempos dependem da carga e do armazenamento.
- Os logs `full-delivery.log`, `build-delivery.log`, `physical-bench-v2.log`, `stage2-worktree.log`, `managed-final.log`, `usage-safety-final.log` e `stage5-final.log` estão em `.build/validation/`. Os comandos abaixo partem da raiz do checkout.

```sh
swift test --filter 'ProtectedSelection|AIUsage|AIToolCatalog|TrashSafetyPolicy|CleanupPreview|NativeCacheSafety|BuildArtifactScanner|CleanTests|CleanNewCategories|CleanReclaimEstimate|CleanPaging|CodeSignClone|SystemIntegration|PermanentDeletion|TrashFlowController'
swift test --filter 'ProtectedSelection|CleanupPreview|CleanupAccounting|SelectiveArtifact|BuildArtifactScanner'
swift test --filter 'SelectiveArtifact|ProjectReview|ManagedCache|ManagedCommand|CleanupAccounting|DiskPrevention|LargeFiles'
swift test
xcodebuild -project Radix.xcodeproj -scheme Radix \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/xcode-derived-data build
git diff --check
```

Para repetir a verificação das telas, use o Debug recém-compilado. Este trecho recusa a abertura se já existir um Sektora em execução ou se o produto não contiver o modo de teste. Não use o aplicativo instalado.

```sh
(
  set -eu
  app="$(git rev-parse --show-toplevel)/.build/xcode-derived-data/Build/Products/Debug/Sektora.app"
  if pgrep -x Sektora; then exit 1; fi
  strings "$app/Contents/MacOS/Sektora.debug.dylib" | grep -q SEKTORA_FIXTURE || exit 1
  mock=$(mktemp -d /private/tmp/SektoraValidation.XXXXXXXX)
  mkdir "$mock/tmp" "$mock/Library"
  open -n --env SEKTORA_FIXTURE=1 --env HOME="$mock" \
    --env CFFIXED_USER_HOME="$mock" --env TMPDIR="$mock/tmp/" "$app"
)
```

Verifique a presença das seis abas de teste e do SSD simulado. Repita as interações acima cancelando os diálogos e encerre somente essa instância. Use exclusivamente os testes automatizados para validar executores e caminhos destrutivos.

## Limites da prova

Os testes exercitam o sistema de arquivos com itens temporários, repositórios fictícios e medições injetadas. Não houve execução de comandos reais de limpeza, desconexão física, observação por 30 dias corridos ou teste de exclusão em um perfil real. Permanecem possíveis alterações externas entre a última verificação e uma chamada por caminho do macOS ou de uma ferramenta nativa. A instalação local reconhecida da ferramenta precisa ser confiável. Um arquivo aberto por um processo sem visibilidade suficiente pode impedir a verificação. Símbolos desconhecidos, instalações alternativas, estruturas novas, permissões insuficientes e falta de prova de regeneração restringem a ação. A medição da árvore de projetos e a validação de segurança têm percursos próprios. Somente os artefatos inventariados e seus cálculos são compartilhados entre Projetos e Limpeza.

## Arquivos alterados

O diff em relação à base contém 59 arquivos modificados, incluindo os cinco que já tinham mudanças locais. Há ainda 21 arquivos novos, incluindo este relatório.

- `Radix/App/` — `CleanupFixtureApp.swift` (novo)
- `Radix/` — `ContentView.swift`, `Localizable.xcstrings`, `RadixApp.swift`
- `Radix/Features/Settings/` — `SettingsView.swift`
- `Radix/Features/Tools/` — `AIUsageView.swift`, `CleanView.swift`, `DiskDiagnosisView.swift`, `LargeFilesView.swift`, `ProjectsView.swift`, `ToolTrashStatus.swift` (novo)
- `Radix/Features/Workspace/` — `FolderInsightsSheet.swift`
- `Radix/Models/` — `TrashSafetyPolicy.swift`
- `Radix/Services/` — `AIToolCatalog.swift`, `AIUsageCleanup.swift`, `AIUsageScanner.swift`, `AppSystemActions.swift`, `ArtifactContents.swift` (novo), `ArtifactGitProbe.swift` (novo), `BuildArtifactScanner.swift`, `CacheCleanup.swift`, `CleanDevRoots.swift`, `CleanDiskSummary.swift`, `CleanLowSpaceAlert.swift`, `CleanPermanentDeletion.swift`, `CleanReclaimEstimate.swift`, `CleanScanEstimates.swift` (novo), `CleanScanner.swift`, `CleanTreeWalker.swift`, `CleanupActivityLog.swift`, `CleanupPreview.swift` (novo), `CleanupSafety.swift` (novo), `CodeSignCloneCleanup.swift`, `DiskSpaceHistory.swift`, `FolderGrowthHistory.swift` (novo), `GitRepositoryFacts.swift`, `GitRepositoryScanner.swift`, `LargeFilesScanner.swift`, `LowSpaceAlertPolicy.swift`, `ManagedCacheLocations.swift` (novo), `NativeCachePreview.swift` (novo), `PermanentDeletion.swift`, `ProjectFamily.swift`, `ProjectSizeBreakdown.swift`, `SystemIntegration.swift`, `ToolTrashExecutor.swift` (novo), `UvCachePrune.swift`
- `Radix/ViewModels/` — `AIUsageModel.swift`, `AppModel.swift`, `CleanModel.swift`, `DiskDiagnosisModel.swift`, `LargeFilesModel.swift`, `ProjectsModel.swift`, `TrashFlowController.swift`
- `RadixCoreTests/` — `AIUsageCleanupTests.swift`, `AIUsagePrecisionTests.swift`, `AIUsageTests.swift`, `AppModelDependencyTests.swift`, `BuildArtifactScannerTests.swift`, `CleanDiskSummaryTests.swift`, `CleanNewCategoriesTests.swift`, `CleanPagingTests.swift`, `CleanReclaimEstimateTests.swift`, `CleanTests.swift`, `CleanupAccountingTests.swift` (novo), `CleanupPreviewTests.swift` (novo), `CodeSignCloneTests.swift`, `DiskPreventionTests.swift` (novo), `LargeFilesTests.swift`, `ManagedCacheLocationsTests.swift` (novo), `ManagedCommandTests.swift` (novo), `NativeCacheSafetyTests.swift` (novo), `PermanentDeletionTests.swift`, `ProjectReviewTests.swift` (novo), `ProjectsTests.swift`, `ProtectedSelectionTests.swift` (novo), `SelectiveArtifactTests.swift` (novo), `SystemIntegrationTests.swift`, `TrashSafetyPolicyTests.swift`
- `docs/reviews/` — `2026-12-26-limpeza-segura.md` (novo)
