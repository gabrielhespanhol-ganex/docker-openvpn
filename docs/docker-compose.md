# Operacao com Docker Compose

Execute os comandos como root em `/etc/openvpn`. Configure `.env`, publique a imagem no Docker Hub e execute `make init`, `make start` e `make status`. Use `make add-client`, `make list-clients` e `make revoke-client` para administrar clientes. Os perfis exportados em `download-configs` possuem modo 0600 e devem ser protegidos.

O Compose usa rede do host e a imagem configuravel por `OPENVPN_IMAGE`; a instalacao nao realiza build. Consulte o README para requisitos, reboot, backup e restauracao.
