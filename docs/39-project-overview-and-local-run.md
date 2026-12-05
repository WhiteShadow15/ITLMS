# Project overview and running it locally on Windows

A single-page tour of IT-ILMS for a new developer, plus the exact steps that got the full stack running on a clean Windows 11 machine. Written from a read of the code and docs on 2026-12-03; verify against the code before relying on a detail. Deeper write-ups are linked from [README.md](README.md).

## 1. What it is

IT-ILMS is an IT institute's learning and management system: admissions, courses, batches, tests, fees, certificates, placements, live classes and reporting. It is built as Spring Boot microservices behind one gateway, with a React web app.

Stack: Java 21, Spring Boot 3.5, Spring Cloud (Gateway, Eureka, Config), PostgreSQL 17, Kafka, Redis, LiveKit, React 19, TypeScript, Tailwind v4, shadcn/ui, Vite.

## 2. Architecture in one picture

```
Browser / Electron / Android
        |
   api-gateway :8080   (JWT check, rate limits, circuit breakers, blocks /internal/)
        |
   Eureka :8761  +  config-server :8888 (serves config-repo/)
        |
 identity 8081  admission 8082  course 8083  batch 8084  assessment 8085
 finance 8086   certificate 8087  placement 8088  notification 8089
 file 8090      liveclass 8091    reporting 8092  codeexec 8093
        |
 one PostgreSQL database per service  +  Kafka  +  Redis  +  LiveKit
```

- Services call each other through Feign (the caller's token is forwarded, so downstream `@PreAuthorize` applies as the original user) or through Kafka events published after the database commit.
- Each service owns its tables. Another service never reads them directly.
- `services/common-lib` holds shared security, exceptions, event DTOs and code generators.

## 3. Services at a glance

| Service | Port | Owns |
|---|---|---|
| identity | 8081 | Accounts, sign-in, rotating refresh tokens, single-session rule, branding |
| admission | 8082 | Leads, students, trainers |
| course | 8083 | Courses, modules, lessons, lesson progress |
| batch | 8084 | Batches (multi-course), enrolments, timetable, attendance, course requests |
| assessment | 8085 | Assignments, tests, proctoring, coding questions, results |
| finance | 8086 | Fee plans, payments, refunds, Razorpay/UPI, GST, payroll, bank reconciliation |
| certificate | 8087 | Certificate workflow, public verification, ID cards |
| placement | 8088 | Companies, jobs, applications, interview stages |
| notification | 8089 | In-app notifications, announcements, email outbox |
| file | 8090 | Uploads and access-controlled downloads |
| liveclass | 8091 | LiveKit rooms, attendance, recording, monitoring |
| reporting | 8092 | Dashboards, audit logs, student progress report |
| codeexec | 8093 | Sandboxed code runs (Judge0/Piston), complexity analysis. No database |

Other folders: `frontend/` (React app), `desktop/` (Electron wrapper for secure tests), `mobile/` (Flutter app, its own ignored repo), `deploy/` (Compose, scripts, k6), `config-repo/` (per-service YAML).

## 4. Rules that are easy to break

- Every endpoint has `@PreAuthorize` with the `Roles` constants, plus an ownership check in the service. Hiding a button is not a control.
- A new endpoint prefix needs a gateway route. Run `node deploy/scripts/check-gateway-routes.mjs`. An anonymous endpoint also needs a gateway `publicPaths` entry and a `PublicEndpoints` bean in the service.
- Schema changes are a new Flyway file `V<n>__snake_case.sql`. Never edit an applied migration.
- Access checks use `principal.hasRole(...)` or `isStaff()` on the backend and `hasRole(roles, [...])` in the frontend. Never compare `role` directly: a person has a main role plus optional extra duties.
- `frontend/src/components/nav-items.ts` and the `ProtectedRoute roles=` lists in `frontend/src/App.tsx` must agree. `ProtectedRoute` is a layout route; do not pass it children.
- batch-service `trainerId` is admission-service `Trainer.id`, not the identity `User.id`. Create trainers with `POST /api/trainers`.
- Build one service with `mvn -q -pl services/<svc> -am clean package`. Keep `-am` or a stale common-lib is used.
- Never commit `deploy/docker/.env`, secrets, the spec PDF or Word lock files. Commit messages are one short sentence, `Area: what changed`, with no `Co-Authored-By` trailer.

## 5. Running the full stack on Windows

### Prerequisites

| Tool | Notes |
|---|---|
| Docker Desktop | Needs WSL2. Not on the shell PATH until a new terminal; binary is `C:\Program Files\Docker\Docker\resources\bin\docker.exe` |
| JDK 21 | `winget install -e --id EclipseAdoptium.Temurin.21.JDK` |
| Maven 3.9 | Not in winget. Unzip `apache-maven-3.9.x-bin.zip` from the Apache site to `C:\tools\maven` and add `C:\tools\maven\bin` to the user PATH |
| Node | Only for the frontend dev server, route checker and smoke test |
| Free RAM | Keep over about 2 GB free. Do not run Maven and Docker builds at the same time |

### Steps

1. Start Docker Desktop and wait until `docker info` answers.
2. Create `deploy/docker/.env` from `.env.example` and replace every `CHANGE_ME`: `POSTGRES_PASSWORD`, `JWT_SECRET`, `BOOTSTRAP_ADMIN_PASSWORD`, `LIVEKIT_API_SECRET`. The file is git-ignored. `start.ps1` refuses to run while any `CHANGE_ME` remains, including in comments.
3. From the repo root run:

   ```powershell
   .\start.ps1
   ```

   It runs `mvn -DskipTests clean package`, then `docker compose ... --profile piston up -d --build`. Use `.\start.ps1 -SkipBuild` to reuse existing jars.
4. Wait until every row is healthy:

   ```powershell
   docker compose -f deploy/docker/docker-compose.yml ps
   ```

### Where things are

| What | URL |
|---|---|
| Web app | http://localhost:5173 |
| Gateway health | http://localhost:8080/actuator/health |
| Swagger | http://localhost:8080/swagger-ui.html |
| Mailpit (caught emails) | see `docker compose ps` for its port |

### Signing in

The first admin is created on startup from `BOOTSTRAP_ADMIN_EMAIL` (default `admin@itinstitute.local`) and `BOOTSTRAP_ADMIN_PASSWORD` in `.env`. With `CAPTCHA_ENABLED=false` no human check is shown.

The login API takes `identifier` (email or phone), `password`, and an optional `captchaToken`:

```powershell
$body = @{ identifier = 'admin@itinstitute.local'; password = '<from .env>' } | ConvertTo-Json
Invoke-RestMethod http://localhost:8080/api/auth/login -Method Post -ContentType 'application/json' -Body $body
```

Access tokens last 30 minutes. Refresh tokens rotate; replaying a spent one revokes all of that user's sessions.

## 6. Frontend only

```powershell
cd frontend
npm install
npm run dev      # http://localhost:5173
npm run build    # tsc + vite build
npm run lint     # oxlint
npm test         # Vitest
$env:PW_CHANNEL='chrome'; npm run e2e   # Playwright, API mocked, no Docker
```

`VITE_API_BASE_URL` is baked in at build time (default `http://localhost:8080`).

## 7. Tests and checks

```bash
mvn -B -ntp clean test                        # backend unit tests, no DB or Docker
node deploy/scripts/check-gateway-routes.mjs  # every controller path is routed
node deploy/scripts/smoke-test.mjs            # end-to-end API check; writes real data, local stack only
```

## 8. Troubleshooting

- **`livekit-egress` restarts with "missing config".** The `livekit/egress` image reads `EGRESS_CONFIG_BODY` or `EGRESS_CONFIG_FILE`, not `EGRESS_CONFIG`. The compose file now uses `EGRESS_CONFIG_BODY`. Egress only affects live-class recording.
- **`start.ps1` stops partway through the Maven build.** A tool or shell time limit killed it. Run it in a normal terminal, or as a detached process.
- **Login returns 400.** The body field is `identifier`, not `email`.
- **A stale jar shows up after `--build`.** `docker compose up --build <svc>` rebuilds from each module's `target/`. Run `mvn clean package` first, infrastructure modules included.
- **`docker` is not found in a shell.** Add `C:\Program Files\Docker\Docker\resources\bin` to PATH or open a new terminal.

## 9. Open points seen while reading (unverified)

These came from reading code, not from running it. Check before acting.

- identity's `POST /api/users` is admin-only, and admission calls it through Feign with the caller's token. A coordinator creating a student or trainer may get a 403.
- batch-service uses `isTrainer()`, which looks at the main role only. A trainer with an extra coordinator duty may still be limited to their own batches, which `32-extra-duties.md` says should not happen.
- Some `*-index-page` files in the frontend choose the student view with `user.role === 'STUDENT'`.
- `reporting` configures `auditRetentionDays=1095` but no job uses it.
- `QUIZ_PUBLISHED` and the `LIVE_CLASS_*` / `LIVE_PARTICIPANT_*` topics are declared with no producer.
- `AGENTS.md` places the nginx config under `deploy/`; it is `frontend/deploy/nginx.conf`.
- The `appx` identity in `desktop/package.json` is still `CHANGE_ME` placeholders.
