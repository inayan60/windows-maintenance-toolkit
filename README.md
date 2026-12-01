# Windows Maintenance Toolkit

Ferramentas de manutenção **sob demanda**, com simulação por padrão, alvos explícitos e testes offline. O módulo separa descoberta do endpoint, política de elegibilidade e aplicação; o orquestrador não procura computadores no domínio nem inicia atividades ao importar o código.

## O que faz — e o que não faz

| Modo | Comportamento |
| --- | --- |
| `Cab` | Seleciona somente arquivos regulares `cab_*`, diretamente em `%SystemRoot%\Temp`, modificados há **mais** de 24 horas. Pode remover esses arquivos apenas com `-Apply` e confirmação. Não recorre em diretórios. |
| `WindowsOld` | Avalia presença, tipo de caminho, idade e janela de rollback. **Não remove `Windows.old`**. Após todos os critérios, retorna `READY_MANUAL`; a limpeza continua sendo uma tarefa do operador pelas ferramentas de armazenamento do Windows. |

A edição pública prioriza segurança em vez de reproduzir uma implantação específica. Não inclui PsExec, credenciais, alterações de ACL, elevação automática, tarefas agendadas, pesquisa de AD, instalação de agentes ou limpeza recursiva de instalações anteriores.

## Arquitetura

```text
Alvos explícitos → plano offline (sem conexão, padrão)
              └→ -Connect → WinRM/Kerberos → endpoint PowerShell 7
                                             ↓
          inventário CIM/arquivos/DISM → política pura → relatório
                                             └→ -Apply + confirmação → somente CAB
```

- `Maintenance.psm1`: política, inventário Windows e operação local protegida por mutex; importar o módulo não executa manutenção.
- `Invoke-Maintenance.ps1`: orquestração sequencial, até vinte seletores explícitos por chamada, sem retry automático. Retorna objetos que o operador pode converter para JSON/CSV.
- `Demo.ps1`: exemplo inteiramente offline.
- `tests/fixtures/inventory.json`: dados fictícios; os caminhos de sistema são apenas valores de fixture.
- `tests/Run-Tests.ps1`: suíte independente de Pester, com adaptadores de inventário e remoção substituídos em memória.

## Requisitos e teste offline

Requer **PowerShell 7.4 ou superior**. A lógica de endpoint suporta estações Windows 10/11; servidores e versões legadas são recusados. Isso não significa que todas as edições/builds desses sistemas tenham sido validadas. Não há instalação de módulos adicionais.

Execute na raiz do projeto:

```powershell
pwsh -NoLogo -NoProfile -File tests/Run-Tests.ps1
pwsh -NoLogo -NoProfile -File Demo.ps1
pwsh -NoLogo -NoProfile -File Invoke-Maintenance.ps1 -Targets endpoint.example.invalid -Mode Cab
```

Os testes não acessam AD, rede, CIM real ou DISM, nem executam a implementação real de exclusão. A política usa uma data de referência fixa. O caminho de `-Apply` é exercitado somente com adaptadores falsos; isso não é uma limpeza real. A demo retorna um plano CAB e uma avaliação `WindowsOld`, sem tocar no endpoint. O terceiro comando retorna `PLANNED_OFFLINE`: **não é uma avaliação do computador informado**.

A suíte foi executada com PowerShell 7.7.0. A sintaxe de todos os scripts também é verificada pelo parser AST. Não há teste remoto nem evidência de limpeza em produção.

## Uso local autorizado

```powershell
Import-Module ./Maintenance.psm1
# Identidade explícita; inventário real local, mas sem remoção:
Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer $env:COMPUTERNAME
Invoke-EndpointMaintenance -Mode WindowsOld -ExpectedComputer $env:COMPUTERNAME
```

Após revisar o plano, aprovar a mudança e confirmar a recuperação dos dados necessários, a aplicação CAB pode ser solicitada por `Invoke-EndpointMaintenance` com os mesmos parâmetros e `-Apply`. A função oferece `SupportsShouldProcess`, `-WhatIf` e confirmação de alto impacto. Não use `-Confirm:$false` em uma primeira avaliação. `WindowsOld -Apply` é recusado antes de consultar o endpoint.

A conta precisa ter as permissões necessárias para ler o inventário e, se aprovada, excluir arquivos. Não há tentativa de obter privilégios ou alterar permissões. `WindowsOld` pode exigir elevação para a consulta DISM; falha ou resposta desconhecida não autoriza limpeza.

## Orquestração autorizada

O padrão de `Invoke-Maintenance.ps1` é construir um plano de seleção sem abrir sessões. Para obter inventário remoto, é necessário fornecer `-Connect` explicitamente:

```powershell
./Invoke-Maintenance.ps1 -Targets endpoint.example.invalid -Mode Cab -Connect
```

Esse exemplo usa um nome reservado e não deve resolver para um equipamento real. Substitua-o somente por um endpoint autorizado. O destino precisa ter WinRM/Kerberos configurado e um endpoint **PowerShell.7** disponível; o código não o instala ou habilita. A identidade remota deve corresponder ao primeiro componente do nome informado, ou a manutenção será recusada. Aliases que não correspondam à identidade real não são aceitos implicitamente.

A aplicação remota exige **ambos** `-Connect` e `-Apply`, além de confirmação por alvo. Não existe seleção vazia significando “todos”, pesquisa de AD, wildcard, intervalo de endereços ou execução paralela. A autenticação usa a identidade atual via Kerberos; o script não desativa validação TLS, não grava senha nem altera `TrustedHosts`.

Uma falha na comunicação retorna `UNKNOWN`, pois a operação pode ter iniciado antes da perda de conexão. Confira o estado no endpoint antes de repetir. A ausência de retry é intencional. Examine todos os objetos de resultado: o retorno do processo não substitui os estados individuais.

## Proteções e limites

- O nome esperado e o tipo/versão de SO são verificados antes de considerar qualquer arquivo elegível.
- O inventário aceita somente raiz Windows convencional em uma unidade local e verifica reparse points em **todos os ancestrais**. Arquivos linkados, diretórios e caminhos fora de `Temp` são excluídos do plano CAB.
- Antes de cada exclusão, o código reconsulta identidade, SO, segurança do caminho, idade, tamanho e horário de modificação. Qualquer divergência interrompe a aplicação com `PARTIAL`.
- A exclusão usa caminho literal, sem recursão, reescrita de ACL, tomada de posse, reboot ou comandos arbitrários.
- Existe uma janela residual de corrida entre a última checagem de caminho e a exclusão. O código não faz operações atômicas por handle nem se propõe a resistir a um administrador local malicioso. Use somente em diretórios e endpoints sob controle confiável.
- O mutex evita concorrência no namespace de sessão Windows correspondente; não substitui coordenação entre ferramentas externas.
- `RemovedBytes` soma os tamanhos dos arquivos excluídos; **não mede espaço livre efetivamente recuperado**, compressão, deduplicação ou blocos compartilhados.

### Janela de rollback

A referência de idade é a data mais recente entre instalação do sistema e criação de `Windows.old`. Uma consulta DISM somente leitura identifica a janela configurada. A política mantém um piso de dez dias; códigos 87/50 usam o limite conservador de sessenta dias, 1168 mantém o piso, e erros desconhecidos, respostas ambíguas ou valores fora de 2–60 dias retornam `SKIPPED_ROLLBACK_CHECK`. No limite exato da janela, a pasta ainda é preservada.

Mesmo com `READY_MANUAL`, não se garante que o rollback seja desejável ou dispensável: o operador deve revisar o plano de recuperação e usar as ferramentas oficiais do Windows. Não há exclusão automática de `Windows.old` nesta versão.

## Recuperação e privacidade

A exclusão CAB é permanente, não usa Lixeira e **não tem undo implementado**. Antes de aplicar, preserve os arquivos necessários por um procedimento de backup aprovado; a recuperação depende dessa cópia. Interromper uma aplicação pode deixar exclusões parciais: reconcilie `RemovedFiles`, `RemovedBytes` e `Status` antes de tentar novamente.

Não são criados relatórios nem agendas automaticamente. Se exportar resultados, trate nomes de computadores e caminhos como dados sensíveis; não os publique. O `.gitignore` exclui a pasta `reports/` e logs, mas não é uma barreira de segurança. Revise cada arquivo antes de versionar.

## Origem e escopo público

Lista explícita de leitura da automação de origem: `endpoint.ps1`, `worker.ps1`, `invoke-target.ps1`, `run-from-agent.ps1` e `test-rollback-policy.ps1`. Nenhum desses arquivos foi copiado integralmente. Lista de publicação desta entrega: `Maintenance.psm1`, `Invoke-Maintenance.ps1`, `Demo.ps1`, `tests/Run-Tests.ps1`, `tests/fixtures/inventory.json`, `.gitignore` e este README. Nenhum arquivo de execução ou configuração particular faz parte da lista.

Foram lidos somente os scripts de endpoint, orquestração e testes autorizados. Seus critérios úteis foram reimplementados com fronteiras de teste explícitas. A lista de entrada se limitou a scripts de endpoint, worker, invocação por alvo/agente e teste da política de rollback; não foram lidos arquivos de configuração privada ou resultados de execuções reais. Implantação, agendas, notificações, evidências, relatórios e inventários do ambiente de origem não foram copiados.

Nenhum cabeçalho de licença foi encontrado nos scripts de origem selecionados. Não há binários ou catálogos de terceiros nesta pasta. A validação é exclusivamente offline: conectividade, permissões de endpoint, espaço liberado e recuperação real permanecem fora do que foi demonstrado.

## Licença

Código sob [MIT](LICENSE), com autorização do titular. Produtos e componentes citados mantêm seus próprios termos; este projeto não é afiliado nem endossado pela Microsoft.
