# Dev filler data (`just dev-seed`): runs inside the dev server node (scripts/dev-win seed), never in prod.
# First run: org "demo", project "app", envs dev + prod, owner admin@ket.local / ket-dev-password, pk/sk keys in
# .dev/keys.txt. Every run: SEED_USERS users (default 200) with SEED_DAYS days (default 30) of backfilled web events
# in the dev env, plus sample flags, cohorts, insights and a config var (skipped when they already exist).
alias Ket.{Actor, Keys, Ops, Repo, Tenancy}
alias Ket.Tenancy.{Environment, Member, Membership, Org, Project}

# the dev node logs every query at debug and rpc forwards it here; quiet it while seeding (restored at the end)
log_level = Logger.level()
Logger.configure(level: :info)

users = String.to_integer(System.get_env("SEED_USERS", "200"))
days = String.to_integer(System.get_env("SEED_DAYS", "30"))

org = Repo.get_by(Org, slug: "demo")

{org, member} =
  if org do
    ms = Repo.get_by!(Membership, org_id: org.id, role: "owner")
    {org, Repo.get!(Member, ms.member_id)}
  else
    {:ok, org} = Tenancy.create_org(%{slug: "demo", name: "Demo"})

    m =
      Repo.insert!(%Member{
        email: "admin@ket.local",
        name: "Admin",
        password_hash: Argon2.hash_pwd_salt("ket-dev-password")
      })

    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    {org, m}
  end

project =
  Repo.get_by(Project, org_id: org.id, slug: "app") ||
    elem(Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"}), 1)

env = fn slug, name, kind ->
  Repo.get_by(Environment, project_id: project.id, slug: slug) ||
    elem(
      Tenancy.create_environment(%{project_id: project.id, slug: slug, name: name, kind: kind}),
      1
    )
end

dev = env.("dev", "Dev", :development)
prod = env.("prod", "Prod", :production)

keys_file = "/repo/.dev/keys.txt"

unless File.exists?(keys_file) do
  lines =
    for e <- [dev, prod], kind <- [:pk, :sk] do
      {:ok, token, _} =
        Keys.issue(%{kind: kind, org_id: org.id, env_id: e.id, name: "dev-#{kind}"})

      "#{e.slug} #{kind}: #{token}"
    end

  File.mkdir_p!(Path.dirname(keys_file))
  File.write!(keys_file, Enum.join(lines, "\n") <> "\n")
end

actor = %Actor{kind: :member, id: member.id, org_id: org.id}

# an existing key/name answers a conflict: fine on re-runs, anything else is printed
op = fn name, params ->
  case Ops.run(name, actor, params) do
    {:ok, r} -> r
    {:error, %{code: :conflict}} -> nil
    {:error, e} -> IO.puts("  #{name}: #{inspect(e)}")
  end
end

# --- events: a small shop funnel per user, spread over `days` days --------------------------------------------
:rand.seed(:exsss, {users, days, System.os_time(:second)})
now = System.os_time(:millisecond)
day = 86_400_000
countries = ~w(IT DE FR US GB ES NL BR JP IN)
plans = ~w(free free free pro pro team)
paths = ~w(/ /pricing /products /products/42 /products/7 /blog /docs /cart)
skus = for i <- 1..40, do: "SKU-#{i}"

# what @ket/js sends (packages/sdk-js/src/ket.ts): the user agent goes as `$user_agent` (the SDK's request header),
# ingest parses it into os / browser / device_type; the screen size per device
browsers = [
  {{1920, 1080},
   "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"},
  {{1512, 982},
   "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"},
  {{393, 852},
   "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"},
  {{412, 915},
   "Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36"}
]
locales = ~w(en-US en-GB it-IT de-DE fr-FR es-ES pt-BR ja-JP)

iso = fn ms -> ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601() end
run_tag = System.os_time(:second) |> Integer.to_string(36)

events =
  for u <- 1..users, reduce: [] do
    acc ->
      uid = "user_#{run_tag}_#{u}"
      anon = Ecto.UUID.generate()
      {{w, h}, ua} = Enum.random(browsers)
      plan = Enum.random(plans)
      first = now - :rand.uniform(days) * day + :rand.uniform(day)
      country = Enum.random(countries)

      # the SDK's event context; country comes from the IP (GeoIP), which a seed has none of
      ctx = %{
        "$lib" => "web",
        "$lib_version" => "1.0.0",
        "$app_version" => "2.4.0",
        "$user_agent" => ua,
        "$locale" => Enum.random(locales),
        "$screen_width" => w,
        "$screen_height" => h
      }

      signup = %{
        "event" => "signup_completed",
        "app_user_id" => uid,
        "anonymous_id" => anon,
        "ts" => iso.(first),
        "context" => ctx,
        "properties" => %{
          "plan" => plan,
          "source" => Enum.random(~w(google newsletter direct twitter))
        },
        "set" => %{"email" => "#{uid}@example.com", "name" => "User #{u}", "plan" => plan},
        "set_once" => %{"first_seen_country" => country}
      }

      sessions =
        for s <- 0..:rand.uniform(8), start = first + s * :rand.uniform(3) * day, start < now do
          sid = Ecto.UUID.generate()

          views =
            for v <- 0..:rand.uniform(6) do
              path = Enum.random(paths)

              %{
                "event" => "$pageview",
                "app_user_id" => uid,
                "session_id" => sid,
                "ts" => iso.(start + v * 40_000),
                "context" => ctx,
                # ket.page(): the URL, title and referrer are event properties
                "properties" => %{
                  "$current_url" => "https://shop.example.com" <> path,
                  "$title" => "Shop",
                  "$referrer" => ""
                }
              }
            end

          sku = Enum.random(skus)
          price = Float.round(5 + :rand.uniform() * 95, 2)
          t = start + 300_000

          funnel =
            [
              {"item_viewed", 0.7, %{"sku" => sku, "price" => price}},
              {"add_to_cart", 0.4, %{"sku" => sku, "price" => price}},
              {"checkout_started", 0.6, %{"items" => 1 + :rand.uniform(3)}},
              {"purchase_completed", 0.7,
               %{"revenue" => price, "currency" => "EUR", "sku" => sku}}
            ]
            |> Enum.reduce_while({[], t}, fn {name, p, props}, {list, t} ->
              if :rand.uniform() < p,
                do:
                  {:cont,
                   {[
                      %{
                        "event" => name,
                        "app_user_id" => uid,
                        "session_id" => sid,
                        "ts" => iso.(t),
                        "context" => ctx,
                        "properties" => props
                      }
                      | list
                    ], t + 60_000}},
                else: {:halt, {list, t}}
            end)
            |> elem(0)

          views ++ funnel
        end

      [signup | List.flatten(sessions)] ++ acc
  end

accepted =
  events
  |> Enum.map(&Map.put(&1, "uuid", Ecto.UUID.generate()))
  |> Enum.chunk_every(1000)
  |> Enum.reduce(0, fn chunk, n ->
    case op.("events.capture", %{env_id: dev.id, events: chunk, historical: true}) do
      %{accepted: a} -> n + a
      _ -> n
    end
  end)

# --- flags, cohorts, insights, config vars ------------------------------------------------------------------
for f <- [
      %{key: "new-checkout", name: "New checkout", value_type: "boolean"},
      %{key: "dark-mode", name: "Dark mode", value_type: "boolean", client_visible: true},
      %{
        key: "plan-size",
        name: "Plan size",
        value_type: "enum",
        enum_values: ["small", "medium", "large"],
        variants: [%{key: "s", value: "small"}, %{key: "l", value: "large"}]
      }
    ] do
  op.("flags.create", Map.put(f, :project_id, project.id))
end

op.("flags.update", %{
  env_id: dev.id,
  key: "new-checkout",
  rules: [
    %{expr: "user.props.plan == \"team\"", serve: "on"},
    %{expr: "true", rollout: 25_000, split: [["on", 100_000]]}
  ]
})

for key <- ["new-checkout", "dark-mode"],
    do: op.("flags.set_state", %{env_id: dev.id, key: key, enabled: true, comment: "seed"})

for {name, rules} <- [
      {"Buyers",
       [%{scope: "behavior", event: "purchase_completed", op: "gte", value: 1, days: 30}]},
      {"Window shoppers",
       [%{scope: "behavior", event: "item_viewed", op: "gte", value: 3, days: 30}]}
    ] do
  op.("cohorts.create", %{
    project_id: project.id,
    name: name,
    definition: %{match: "all", rules: rules}
  })
end

for {name, query} <- [
      {"Daily active users",
       %{
         kind: "trends",
         date_range: %{from: "-30d"},
         interval: "day",
         series: [%{event: "$pageview", math: "unique_users"}]
       }},
      {"Purchases per day",
       %{
         kind: "trends",
         date_range: %{from: "-30d"},
         interval: "day",
         series: [%{event: "purchase_completed", math: "total"}]
       }},
      {"Top events",
       %{
         kind: "sql",
         query: "SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC LIMIT 20"
       }}
    ] do
  existing = op.("insights.list", %{project_id: project.id})
  names = for i <- (existing && existing[:items]) || [], do: i[:name] || i["name"]

  if name not in names,
    do: op.("insights.create", %{project_id: project.id, name: name, query: query})
end

op.("config_vars.create", %{
  project_id: project.id,
  key: "maxFreeUserDiscount",
  type: "number",
  default: 10,
  values: %{prod.id => 25}
})

IO.puts("""
seeded #{accepted} events for #{users} users in demo/app/dev
login: admin@ket.local / ket-dev-password   keys: .dev/keys.txt
""")

Logger.configure(level: log_level)
