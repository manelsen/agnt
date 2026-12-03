package tests

// Testes do cofre de segredos (`agnt_util/vault.odin`).
//
// O que é provado aqui: o formato fecha e abre, chave errada FALHA (é o ponto
// inteiro da autenticação), arquivo alterado falha, arquivo em claro é
// reconhecido como "não é cofre" (para a migração poder acontecer), e a
// migração preguiçosa cifra na leitura sem perder o conteúdo.
//
// O que NÃO é provado aqui: que o cofre resiste a quem lê o diretório de
// estado na mesma máquina. Ele não resiste — a chave mora ao lado. Ver
// docs/cofre-de-segredos.md §modelo de ameaça.

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

import agnt_util "../src/agnt_util"

vault_tmp_dir :: proc(t: ^testing.T, nome: string) -> string {
	// Diretório próprio por teste: o cofre grava `vault.key`, e dois testes
	// concorrentes no mesmo diretório gerariam chaves diferentes.
	dir := strings.concatenate({"/tmp/agnt_vault_", nome})
	if err := os.remove_all(dir); err != nil {
		// pode não existir: só queremos o estado limpo
	}
	_ = os.make_directory(dir)
	return dir
}

@(test)
test_cofre_fecha_e_abre :: proc(t: ^testing.T) {
	dir := vault_tmp_dir(t, "ciclo")
	defer os.remove_all(dir)
	defer delete(dir)

	key, created, err := agnt_util.vault_load_or_create_key(dir)
	testing.expect_value(t, err, "")
	testing.expect(t, created, "primeira chamada deveria criar a chave")
	testing.expect_value(t, len(key), agnt_util.VAULT_KEY_SIZE)
	defer delete(key)

	segredo := `{"access_token":"cavalo-bateria-grampo"}`
	sealed, seal_err := agnt_util.vault_seal(key, transmute([]byte)segredo)
	testing.expect_value(t, seal_err, "")
	defer delete(sealed)

	// O texto cifrado NÃO contém o segredo, e tem o cabeçalho.
	testing.expect(t, !strings.contains(sealed, "cavalo"), "texto cifrado vazou o segredo")
	testing.expect(t, strings.has_prefix(sealed, agnt_util.VAULT_MAGIC), "falta a linha mágica")

	plain, is_vault, open_err := agnt_util.vault_open(key, sealed)
	testing.expect_value(t, open_err, "")
	testing.expect(t, is_vault, "deveria ser reconhecido como cofre")
	defer delete(plain)
	testing.expect_value(t, string(plain), segredo)
}

@(test)
test_cofre_chave_errada_falha :: proc(t: ^testing.T) {
	// O teste que justifica o AEAD: sem autenticação, chave errada devolveria
	// lixo e o erro apareceria longe da causa (JSON inválido de OAuth).
	dir := vault_tmp_dir(t, "chave")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	sealed, _ := agnt_util.vault_seal(key, transmute([]byte)string("segredo real"))
	defer delete(sealed)

	outra := make([]byte, agnt_util.VAULT_KEY_SIZE)
	defer delete(outra)
	for i in 0 ..< len(outra) do outra[i] = key[i] ~ 0xFF // uma chave diferente

	plain, is_vault, err := agnt_util.vault_open(outra, sealed)
	testing.expect(t, is_vault, "ainda é cofre, só a chave está errada")
	testing.expect(t, plain == nil, "não deveria devolver texto")
	testing.expect(t, len(err) > 0, "deveria explicar que a chave não abre")
	testing.expect(t, strings.contains(err, "chave"), "mensagem deveria falar de chave: %s", err)
}

@(test)
test_cofre_arquivo_alterado_falha :: proc(t: ^testing.T) {
	dir := vault_tmp_dir(t, "adulterado")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	sealed, _ := agnt_util.vault_seal(key, transmute([]byte)string(`{"k":"v"}`))
	defer delete(sealed)

	// Troca um caractere do base64: 1 bit fora do lugar basta para a tag não
	// fechar. Sem isso, um cofre truncado por queda de energia decifraria
	// parcialmente e passaria como válido.
	chars := make([]byte, len(sealed))
	defer delete(chars)
	copy(chars, transmute([]byte)sealed)
	alvo := -1
	for i := len(agnt_util.VAULT_MAGIC) + 1; i < len(chars); i += 1 {
		if chars[i] >= 'A' && chars[i] <= 'z' {
			alvo = i
			break
		}
	}
	testing.expect(t, alvo > 0, "não achei caractere de base64 para alterar")
	if alvo > 0 {
		chars[alvo] = chars[alvo] == 'A' ? 'B' : 'A'
	}

	plain, is_vault, err := agnt_util.vault_open(key, string(chars))
	testing.expect(t, is_vault, "continua sendo cofre")
	testing.expect(t, plain == nil, "arquivo alterado não pode decifrar")
	testing.expect(t, len(err) > 0, "deveria recusar com mensagem")
}

@(test)
test_cofre_reconhece_arquivo_em_claro :: proc(t: ^testing.T) {
	// O formato antigo (JSON puro) precisa ser reconhecido como "não é cofre",
	// não como erro — é isso que permite a migração automática.
	dir := vault_tmp_dir(t, "claro")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	plain, is_vault, err := agnt_util.vault_open(key, `{"servers":{}}`)
	testing.expect(t, !is_vault, "JSON em claro não é cofre")
	testing.expect(t, err == "", "não é erro: é só outro formato")
	testing.expect(t, plain == nil, "sem texto a devolver")
}

@(test)
test_cofre_chave_nao_e_recriada :: proc(t: ^testing.T) {
	// Se a chave fosse regerada a cada boot, todo segredo já cifrado viraria
	// lixo silenciosamente.
	dir := vault_tmp_dir(t, "estavel")
	defer os.remove_all(dir)
	defer delete(dir)

	key1, created1, _ := agnt_util.vault_load_or_create_key(dir)
	testing.expect(t, created1, "primeira: cria")
	defer delete(key1)

	key2, created2, _ := agnt_util.vault_load_or_create_key(dir)
	testing.expect(t, !created2, "segunda: reusa")
	defer delete(key2)

	testing.expect_value(t, string(key1), string(key2))
}

@(test)
test_cofre_chave_com_tamanho_errado_e_recusada :: proc(t: ^testing.T) {
	dir := vault_tmp_dir(t, "truncada")
	defer os.remove_all(dir)
	defer delete(dir)

	path := agnt_util.vault_key_path(dir, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]byte)string("curta"))

	_, _, err := agnt_util.vault_load_or_create_key(dir)
	defer if len(err) > 0 do delete(err)
	testing.expect(t, len(err) > 0, "chave truncada deveria ser recusada, não usada")
	testing.expect(t, strings.contains(err, "bytes"), "mensagem deveria falar de tamanho: %s", err)
}

@(test)
test_cofre_chave_truncada_sem_double_free :: proc(t: ^testing.T) {
	// Regressão: `vault_load_or_create_key` tinha `defer delete(data)` e um
	// segundo `delete(data)` no caminho de tamanho errado. O tracking allocator
	// tolera o double free; o heap real (e o ASan) não.
	dir := vault_tmp_dir(t, "truncada_heap")
	defer os.remove_all(dir)
	defer delete(dir)

	path := agnt_util.vault_key_path(dir, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]byte)string("curta"))

	// O alocador padrão do runner é uma rollback stack: free vira no-op e o
	// double free passaria despercebido. Com o heap real, ASan aborta no
	// segundo free. O `context.allocator` também precisa ser o heap porque o
	// caminho defeituoso libera com ele, não com o alocador da leitura.
	orig := context.allocator
	context.allocator = runtime.heap_allocator()
	key, created, err := agnt_util.vault_load_or_create_key(dir, runtime.heap_allocator())
	context.allocator = orig
	defer if len(err) > 0 do delete(err, runtime.heap_allocator())

	testing.expect(t, key == nil, "chave truncada não pode ser usada")
	testing.expect(t, !created, "não deveria criar outra chave")
	testing.expect(t, len(err) > 0, "deveria explicar o erro")
}

@(test)
test_cofre_migra_arquivo_em_claro_na_leitura :: proc(t: ^testing.T) {
	dir := vault_tmp_dir(t, "migra")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	path := strings.concatenate({dir, "/segredo.env"}, context.temp_allocator)
	original := "OPENAI_API_KEY=sk-teste-123\n"
	_ = os.write_entire_file(path, transmute([]byte)original)

	// 1ª leitura: devolve o conteúdo e cifra o arquivo.
	lido, err := agnt_util.vault_read_file(key, path)
	testing.expect_value(t, err, "")
	defer delete(lido)
	testing.expect_value(t, string(lido), original)

	// O arquivo em disco agora está cifrado, e não vaza a chave.
	em_disco, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, strings.has_prefix(string(em_disco), agnt_util.VAULT_MAGIC),
		"arquivo deveria ter sido cifrado na leitura")
	testing.expect(t, !strings.contains(string(em_disco), "sk-teste-123"),
		"o arquivo cifrado vazou a chave de API")

	// 2ª leitura: abre o cofre e devolve o MESMO conteúdo.
	lido2, err2 := agnt_util.vault_read_file(key, path)
	testing.expect_value(t, err2, "")
	defer delete(lido2)
	testing.expect_value(t, string(lido2), original)
}

@(test)
test_cofre_grava_atomico :: proc(t: ^testing.T) {
	// Temporário + rename: o `.tmp` não pode sobrar depois do sucesso.
	dir := vault_tmp_dir(t, "atomico")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	path := strings.concatenate({dir, "/x.json"}, context.temp_allocator)
	err := agnt_util.vault_write_file(key, path, transmute([]byte)string("primeiro"))
	testing.expect_value(t, err, "")
	err2 := agnt_util.vault_write_file(key, path, transmute([]byte)string("segundo"))
	testing.expect_value(t, err2, "")

	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	testing.expect(t, !os.exists(tmp), "o .tmp deveria ter sido renomeado")

	lido, _ := agnt_util.vault_read_file(key, path)
	defer delete(lido)
	testing.expect_value(t, string(lido), "segundo")
}

@(test)
test_cofre_permissoes_da_chave :: proc(t: ^testing.T) {
	// 0600: outro usuário da máquina não lê a chave. Sem isso, o cofre cifra
	// contra backup vazado mas entrega tudo para quem tem shell na máquina.
	dir := vault_tmp_dir(t, "perm")
	defer os.remove_all(dir)
	defer delete(dir)

	key, _, _ := agnt_util.vault_load_or_create_key(dir)
	defer delete(key)

	path := agnt_util.vault_key_path(dir, context.temp_allocator)
	info, err := os.stat(path, context.temp_allocator)
	testing.expect(t, err == nil, "stat da chave deveria funcionar")
	if err == nil {
		testing.expect(t, .Read_User in info.mode, "dono deveria poder ler")
		testing.expect(t, .Read_Group not_in info.mode, "grupo não deveria poder ler")
		testing.expect(t, .Read_Other not_in info.mode, "outros não deveriam poder ler")
	}
}

// --- Separação do `.env`: público vs segredo ---
//
// Esta é a correção de um bug encontrado na primeira execução real: cifrar o
// `.env` inteiro e remover o original fez o agente subir sem provedor, porque
// `OPENAI_COMPATIBLE_API_BASE` e `DEFAULT_MODEL` não são segredo e sumiram
// junto. O `.env` público fica; só os segredos vão para `.env.enc`.

import agnt_config "../src/config"

@(test)
test_env_separa_segredo_de_configuracao :: proc(t: ^testing.T) {
	entrada := `# comentário
OPENAI_COMPATIBLE_API_BASE=http://localhost/v1
OPENAI_COMPATIBLE_API_KEY=sk-123
DEFAULT_MODEL=gpt
TELEGRAM_TOKEN=999:abc
AGNT_HOOK_PORT=8080
ZAI_API_KEY=z-1
SOME_SECRET=ss
DB_PASSWORD=pw
AWESOME_KEY_VAULT=nope`

	publico, segredo := agnt_config.split_env_by_secret(entrada)
	defer delete(publico)
	defer delete(segredo)

	// Segredos: saem do público.
	for nome in ([]string{"sk-123", "999:abc", "z-1", "ss", "pw"}) {
		testing.expectf(t, !strings.contains(publico, nome), "segredo %q ficou no público", nome)
		testing.expectf(t, strings.contains(segredo, nome), "segredo %q não foi para o cofre", nome)
	}
	// Configuração: fica no público, e NÃO vai para o cofre.
	for nome in ([]string{"http://localhost/v1", "DEFAULT_MODEL=gpt", "AGNT_HOOK_PORT=8080"}) {
		testing.expectf(t, strings.contains(publico, nome), "config %q deveria ficar em claro", nome)
		testing.expectf(t, !strings.contains(segredo, nome), "config %q não deveria ser cifrada", nome)
	}
	// Comentário também fica: não é segredo e ajuda quem lê o arquivo.
	testing.expect(t, strings.contains(publico, "# comentário"), "comentário deveria ficar")
}

@(test)
test_env_sem_segredo_nao_cria_cofre :: proc(t: ^testing.T) {
	// Nada a cifrar: não gera `.env.enc` vazio, que só confundiria.
	publico, segredo := agnt_config.split_env_by_secret("DEFAULT_MODEL=gpt\nAGNT_HOME=/tmp\n")
	defer delete(publico)
	defer delete(segredo)

	testing.expect_value(t, len(segredo), 0)
	testing.expect(t, strings.contains(publico, "DEFAULT_MODEL"))
}

@(test)
test_env_reconhece_padroes_de_segredo :: proc(t: ^testing.T) {
	casos := []struct {
		chave:   string,
		segredo: bool,
	}{
		{"OPENAI_COMPATIBLE_API_KEY", true},
		{"TELEGRAM_TOKEN", true},
		{"CLIENT_SECRET", true},
		{"DB_PASSWORD", true},
		{"MY_KEY", true},
		{"DEFAULT_MODEL", false},
		{"AGNT_HOME", false},
		{"AGNT_HOOK_PORT", false},
		{"KEYRING_PATH", false}, // contém "KEY" mas não termina em `_KEY`
	}
	for caso in casos {
		obtido := agnt_config.is_secret_key(caso.chave)
		testing.expectf(t, obtido == caso.segredo,
			"is_secret_key(%q) = %v, esperava %v", caso.chave, obtido, caso.segredo)
	}
}
