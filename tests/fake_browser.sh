#!/bin/sh
# Navegador dublê dos testes: GET na URL e segue redirects (como um browser).
curl -sS -L --max-time 10 "$1" -o /dev/null
