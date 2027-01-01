# Nim Commander 0.1

Protótipo original de um agente de administração nativo, escrito em Nim 2.4.4.
O núcleo usa o transporte MCP stdio, com JSON-RPC 2.0 e o handshake 2025-11-25.
Ele não abre portas, não usa Node.js no agente e não depende das credenciais
ou do protocolo privado do Desktop Commander Remote.

## Executar localmente (Linux)

```sh
nim c -d:release --mm:orc -o:nim-commander src/nim_commander.nim
mkdir -p "$HOME/nim-commander-workspace"
chmod 700 "$HOME/nim-commander-workspace"
./nim-commander --root="$HOME/nim-commander-workspace"
```

No cliente MCP local, configure o executável e o argumento `--root=/caminho/isolado`.
Adicione `--allow-write` apenas se quiser permitir criação/edição. As tarefas de
manutenção opcionais são argv exatos definidos pelo operador em um JSON
**fora** da pasta autorizada, por exemplo `--tasks=/caminho/confiavel/tasks.json`.
O exemplo habilita apenas a leitura de uptime. Não coloque scripts, chaves nem
credenciais na pasta autorizada.

### Ferramentas

- `host_stats` — RAM, swap, load, uptime reais do Linux.
- `list_directory`, `read_file` — leitura delimitada, relativa à raiz.
- `create_file` — publicação de arquivo novo por link atômico, sem sobrescrever.
- `replace_file` — troca atômica com conteúdo esperado; rejeita conflito.
- `list_tasks`, `run_task` — tarefas aprovadas na configuração, sem comando
  ou argumentos arbitrários fornecidos no pedido MCP.

A criação e edição exigem `--allow-write`. O agente rejeita traversal,
sinônimos por symlink, hardlinks, arquivos especiais, nomes ocultos e alguns
nomes comuns de credenciais. Limita arquivos (256 KiB), saída (64 KiB),
mensagens (2 MiB), número de entradas listadas e tempo do processo (30 s).
A execução usa argv fixo, ambiente mínimo e não usa um shell implícito.

## Testes

```sh
python3 tests/test_protocol.py
# Opcional: cliente oficial MCP Python 1.x instalado
python3 tests/test_mcp_sdk.py
```

Os testes aceitam `nim-commander` (build acima) ou `nim_commander` (nome
padrão do Nimble). Se os dois existirem, o primeiro tem prioridade. Para
testar outro binário, selecione-o explicitamente, por exemplo:

```sh
NIM_COMMANDER_BIN=./nim_commander python3 tests/test_protocol.py
```

A versão esperada do compilador é 2.4.4. Para uma versão diferente suportada
pelo manifesto, defina `NIM_COMMANDER_EXPECTED_NIM` com a versão usada no build.
Os dois testes verificam a versão reportada pelo executável, não apenas o PATH.

O binário disponibilizado foi compilado e testado em Linux x86_64.
O processo não foi instalado na VPS Oracle. A implementação usa descritores
Linux e `openat`; Windows exige backend específico e testes de reparse points.
O executável é dinâmico via libc: recompilar com Nim 2.4.4 na máquina alvo
se houver incompatibilidade de glibc.

## Limites e próxima fase

- Prova de conceito local, **não** um serviço remoto de produção.
- Não é uma barreira contra processos que compartilham o mesmo UID ou que
  modificam a pasta simultaneamente. Executar com usuário dedicado, diretórios
  privados e sem permissões de administrador. A edição detecta alteração antes
  da publicação, mas não é um lock entre editores independentes.
- As tarefas fixas devem ser confiáveis e executáveis não devem estar expostos
  a usuários não confiáveis; a execução pode operar com as permissões do usuário
  Linux. O timeout interrompe o filho direto, não garante eliminar descendentes.
  Não configurar tarefas que criam processos em segundo plano nesta versão.
- Sem conexão automática com o plugin existente, endpoint HTTP, terminal remoto,
  sudo, instalação de serviços ou acesso root.
- Para operação independente do PC: instalar e validar por canal de administração
  autorizado; implementar transporte MCP oficialmente suportado, autenticação
  forte e revogável, identidade do dispositivo, política de aprovação das
  operações privilegiadas e auditoria. Nunca ampliar o túnel read-only de saúde
  para comandos nem expor terminal aberto na internet.

Referência: https://modelcontextprotocol.io/specification/2025-11-25
