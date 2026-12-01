package agnt_util

import "core:crypto/chacha20poly1305"
import "core:crypto/hkdf"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"

// Cofre de segredos: cifra os arquivos que guardam credenciais.
//
// Modelo de ameaça — o que ISTO protege e o que NÃO protege:
//
//   protege  backup/sync vazado (Dropbox, Time Machine, git acidental),
//            cópia do diretório de estado para outra máquina,
//            outro usuário do host lendo por engano,
//            disco/volume descartado sem wipe.
//
//   NÃO      quem lê o diretório de estado NA MESMA máquina, como o próprio
//   protege  usuário do agente. A chave mora ao lado do arquivo, 0600. Contra
//            isso só senha (Argon2id) ou keyring de SO — e este ambiente não
//            tem keyring, dbus nem TPM, medido. Ver docs/cofre-de-segredos.md.
//
// Sem senha, de propósito: `load_tokens` roda no boot do serviço (MCP, HTTP),
// quando não há ninguém para digitar. Um cofre que pede senha às 3h da manhã
// numa tarefa agendada é um cofre que quebra o produto.
//
// Formato de arquivo cifrado (texto, para não estragar `git diff` nem `cat`):
//
//   agnt-vault-1
//   <base64: nonce(24) || tag(16) || ciphertext(n)>
//
// A primeira linha é a única coisa em claro. Ela carrega versão e algoritmo,
// então um arquivo de versão futura falha com mensagem clara em vez de erro de
// autenticação indecifrável.

VAULT_MAGIC :: "agnt-vault-1"
VAULT_KEY_FILE :: "vault.key"
VAULT_KEY_SIZE :: 32
VAULT_NONCE_SIZE :: 24 // XChaCha20: nonce de 24 bytes, seguro com aleatório
VAULT_TAG_SIZE :: 16

// AAD fixo: amarra o conteúdo cifrado à versão do formato. Cifrar o mesmo dado
// com outro AAD não autentica — impede reaproveitar blob entre versões.
// AAD como ARRAY (não string): `transmute([]byte)constante_string` não é
// expressão constante em Odin. Array é.
VAULT_AAD_CHARS := [12]u8{'a','g','n','t','-','v','a','u','l','t','-','1'}

// Deriva a chave real do arquivo com HKDF-SHA256.
//
// Por que derivar em vez de usar os 32 bytes direto: o arquivo `vault.key` é
// também a única entrada de entropia persistida da máquina. O HKDF separa
// "material de chave" de "chave de uso", e deixa espaço para amanhã derivar
// uma segunda chave (ex.: subchave por arquivo) sem trocar o arquivo de chave.
vault_derive_key :: proc(raw: []byte, out: []byte) {
	info := "agnt vault key v1"
	hkdf.extract_and_expand(.SHA256, nil, raw, transmute([]byte)info, out)
}

// Caminho da chave: ao lado do diretório de configuração, não dentro de
// `servers/` — o arquivo de chave não é um segredo em si, é o que permite
// decifrar os outros.
vault_key_path :: proc(config_dir: string, allocator := context.allocator) -> string {
	return strings.concatenate({config_dir, "/", VAULT_KEY_FILE}, allocator)
}

// Lê a chave existente ou cria uma nova (0600, de `/dev/urandom`).
//
// `created` diz se acabou de nascer: quem chamou usa isso para cifrar o que
// estava em claro. Criar a chave não cifra nada sozinho — a decisão de migrar é
// do chamador, e é idempotente.
vault_load_or_create_key :: proc(
	config_dir: string,
	allocator := context.allocator,
) -> (key: []byte, created: bool, err: string) {
	path := vault_key_path(config_dir, context.temp_allocator)

	if data, read_err := os.read_entire_file(path, allocator); read_err == nil {
		defer if len(data) != VAULT_KEY_SIZE do delete(data)
		if len(data) != VAULT_KEY_SIZE {
			delete(data)
			return nil, false, fmt.aprintf(
				"chave do cofre em %s tem %d bytes, esperava %d — recusando usar. "+
				"Apague o arquivo para gerar outra (os segredos cifrados com a antiga "+
				"deixam de abrir).",
				path, len(data), VAULT_KEY_SIZE,
			)
		}
		return data, false, ""
	}

	// Não existe: cria. `os.make_directory` porque o primeiro boot pode não ter
	// criado o diretório de configuração ainda.
	os.make_directory(config_dir)

	raw := make([]byte, VAULT_KEY_SIZE, allocator)
	if err_rand := vault_fill_random(raw); err_rand != "" {
		delete(raw)
		return nil, false, err_rand
	}

	if write_err := os.write_entire_file(path, raw); write_err != nil {
		delete(raw)
		return nil, false, fmt.aprintf("não consegui gravar a chave em %s: %v", path, write_err)
	}
	// 0600 ANTES de qualquer segredo ser cifrado com ela. `write_entire_file`
	// cria com o umask do processo (022) — o mesmo cuidado do `.env`.
	os.chmod(path, os.Permissions{.Read_User, .Write_User})

	return raw, true, ""
}

// Lê entropia de `/dev/urandom`. Não uso `core:math/rand` porque a semente
// dele depende de fonte que não controlo, e chave de criptografia não aceita
// "provavelmente aleatório".
vault_fill_random :: proc(buf: []byte) -> string {
	f, open_err := os.open("/dev/urandom")
	if open_err != nil {
		return fmt.aprintf("sem /dev/urandom: %v", open_err)
	}
	defer os.close(f)

	total := 0
	for total < len(buf) {
		n, read_err := os.read(f, buf[total:])
		if read_err != nil || n <= 0 {
			return fmt.aprintf("falha lendo /dev/urandom em %d/%d bytes", total, len(buf))
		}
		total += n
	}
	return ""
}

// Cifra `plaintext` e devolve o arquivo no formato `agnt-vault-1`.
// O resultado inclui a linha mágica e o base64 — é o conteúdo final do arquivo.
vault_seal :: proc(key: []byte, plaintext: []byte, allocator := context.allocator) -> (out: string, err: string) {
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)

	// nonce(24) || tag(16) || ciphertext(n), num buffer só.
	blob := make([]byte, VAULT_NONCE_SIZE + VAULT_TAG_SIZE + len(plaintext), context.temp_allocator)
	nonce := blob[:VAULT_NONCE_SIZE]
	tag := blob[VAULT_NONCE_SIZE:VAULT_NONCE_SIZE + VAULT_TAG_SIZE]
	cipher := blob[VAULT_NONCE_SIZE + VAULT_TAG_SIZE:]

	if rand_err := vault_fill_random(nonce); rand_err != "" {
		return "", rand_err
	}

	aad := VAULT_AAD_CHARS[:]
	chacha20poly1305.seal(&ctx, cipher, tag, nonce, aad, plaintext)

	encoded, _ := base64.encode(blob, base64.ENC_TABLE, allocator)
	defer delete(encoded)

	return strings.concatenate({VAULT_MAGIC, "\n", encoded, "\n"}, allocator), ""
}

// Abre um arquivo do formato `agnt-vault-1`.
//
// Devolve `plaintext, true, ""` quando abre; `nil, false, ""` quando o conteúdo
// NÃO é de cofre (arquivo em claro da versão antiga — quem chamou decide migrar);
// e erro em texto quando É cofre mas não abre (chave errada, arquivo corrompido).
vault_open :: proc(key: []byte, raw: string, allocator := context.allocator) -> (plaintext: []byte, is_vault: bool, err: string) {
	text := strings.trim_space(raw)
	if !strings.has_prefix(text, VAULT_MAGIC) {
		return nil, false, ""
	}

	// Pula a linha mágica.
	rest := text[len(VAULT_MAGIC):]
	rest = strings.trim_left_space(rest)
	if len(rest) == 0 {
		return nil, true, "cofre vazio: arquivo tem cabeçalho e nenhum dado"
	}

	blob, dec_err := base64.decode(rest, base64.DEC_TABLE, nil, allocator)
	if dec_err != nil {
		return nil, true, fmt.aprintf("cofre corrompido: base64 inválido (%v)", dec_err)
	}
	defer delete(blob)

	if len(blob) < VAULT_NONCE_SIZE + VAULT_TAG_SIZE {
		return nil, true, fmt.aprintf(
			"cofre truncado: %d bytes, mínimo %d",
			len(blob), VAULT_NONCE_SIZE + VAULT_TAG_SIZE,
		)
	}

	nonce := blob[:VAULT_NONCE_SIZE]
	tag := blob[VAULT_NONCE_SIZE:VAULT_NONCE_SIZE + VAULT_TAG_SIZE]
	cipher := blob[VAULT_NONCE_SIZE + VAULT_TAG_SIZE:]

	out := make([]byte, len(cipher), allocator)

	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key)
	aad := VAULT_AAD_CHARS[:]

	if !chacha20poly1305.open(&ctx, out, nonce, aad, cipher, tag) {
		delete(out)
		// Mensagem que diz o que fazer. "Erro de autenticação" sozinho manda o
		// usuário procurar bug no código em vez de olhar a chave.
		return nil, true, "não consegui abrir o cofre: chave errada ou arquivo alterado " +
			"(a chave fica em vault.key, ao lado; se ela foi trocada, os segredos " +
			"cifrados com a antiga não abrem mais)"
	}

	return out, true, ""
}

// Lê um arquivo e devolve o texto em claro, cifrando-o no caminho se ainda
// estiver em claro ("migração preguiçosa": o arquivo vira cofre na primeira vez
// que o agente o lê, sem passo de migração separado e sem janela de dois
// formatos convivendo).
//
// Devolve o conteúdo em claro e um aviso opcional para o log.
vault_read_file :: proc(
	key: []byte,
	path: string,
	allocator := context.allocator,
) -> (content: []byte, err: string) {
	data, read_err := os.read_entire_file(path, allocator)
	if read_err != nil {
		return nil, fmt.aprintf("não consegui ler %s: %v", path, read_err)
	}

	plain, is_vault, open_err := vault_open(key, string(data), allocator)
	if open_err != "" {
		delete(data)
		return nil, open_err
	}
	if is_vault {
		delete(data)
		return plain, ""
	}

	// Em claro: migra. Falha de escrita NÃO derruba a leitura — o processo
	// segue com o segredo em mãos e tenta de novo na próxima; perder o acesso
	// por causa de disco cheio seria pior que ficar um boot em claro.
	if sealed, seal_err := vault_seal(key, data, allocator); seal_err == "" {
		defer delete(sealed)
		if write_err := os.write_entire_file(path, transmute([]byte)sealed); write_err == nil {
			os.chmod(path, os.Permissions{.Read_User, .Write_User})
			fmt.printf("[Cofre] %s cifrado (migração automática).\n", path)
		}
	}
	return data, ""
}

// Grava um segredo cifrado, de forma atômica.
//
// Temporário + rename: uma queda no meio da escrita deixa o arquivo antigo
// intacto, não um cofre pela metade — e um cofre pela metade, por ser
// autenticado, seria ilegível para sempre.
vault_write_file :: proc(
	key: []byte,
	path: string,
	plaintext: []byte,
	allocator := context.allocator,
) -> string {
	sealed, seal_err := vault_seal(key, plaintext, allocator)
	if seal_err != "" do return seal_err
	defer delete(sealed)

	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if write_err := os.write_entire_file(tmp, transmute([]byte)sealed); write_err != nil {
		return fmt.aprintf("não consegui escrever %s: %v", tmp, write_err)
	}
	os.chmod(tmp, os.Permissions{.Read_User, .Write_User})

	if move_err := os.rename(tmp, path); move_err != nil {
		os.remove(tmp)
		return fmt.aprintf("não consegui substituir %s: %v", path, move_err)
	}
	return ""
}
