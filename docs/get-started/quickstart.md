# Quickstart

Run Ket on one machine with Docker Compose: the server, ClickHouse for analytics and SQLite for configuration,
in about five minutes. You need Docker with Compose.

## 1. Get the compose file

```sh
git clone https://github.com/lu2000luk/ket.git
cd ket/deploy/compose
cp .env.example .env
```

## 2. Set the two required secrets

Open `.env` and fill in:

```sh
KET_SECRET_KEY_BASE=   # openssl rand -base64 64 | tr -d '\n'
KET_CH_PASSWORD=       # any password; values starting with change-me are rejected
```

Every other setting has a default; `.env.example` lists them all.

## 3. Start Ket

```sh
docker compose up --build -d --wait
```

`--wait` returns once Ket answers its readiness check. To check by hand:

```sh
curl http://127.0.0.1:9090/_health/ready
```

## 4. Create your account and first project

```sh
docker compose exec ket /opt/ket/bin/ket-entry admin create you@example.com --project app
```

It asks for a password (12 characters or more) and creates:

- you, as owner of the organization `default`
- the project `app` with two environments, `dev` (development) and `prod` (production)

## 5. Sign in

Open http://localhost:8080 and sign in with that email and password. The dashboard opens on the project `app`;
the switcher at the top of the sidebar moves between `dev` and `prod`.

To stop Ket, run `docker compose down`. Your data stays in the Docker volumes; `docker compose up -d` brings it
back.

## Next

- [Send your first event](first-event.md)
- [Ship your first flag](first-flag.md)
- [Run your first script](first-script.md)
- Put it on a real domain with TLS: [reverse proxy and CDN](../hosting/reverse-proxy.md) and `KET_PUBLIC_URL`
- Other ways to install: [`ket-setup`](../hosting/setup-cli.md), [the image without Compose](../hosting/docker.md),
  [single binaries](../hosting/binaries.md), [Kubernetes](../hosting/kubernetes.md), [Railway](../hosting/railway.md)
