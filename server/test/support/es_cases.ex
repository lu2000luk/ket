defmodule Ket.Test.EsCases do
  @moduledoc false
  # the Elasticsearch search subset of 21 §5.3.5: `{index, body}` per supported construct, and the refused ones
  use Boundary, check: [in: false, out: false]

  @range %{
    "range" => %{
      "@timestamp" => %{"gte" => "2026-11-01T10:00:00Z", "lte" => "2026-11-01T12:00:00Z"}
    }
  }

  def searches do
    [
      {"ket-logs", %{}},
      {"ket-logs", %{"query" => %{"match_all" => %{}}, "size" => 10}},
      {"ket-logs", %{"query" => %{"match_none" => %{}}}},
      {"ket-logs", %{"query" => %{"term" => %{"service.name" => "checkout"}}}},
      {"ket-logs", %{"query" => %{"term" => %{"log.level" => %{"value" => "error"}}}}},
      {"ket-logs", %{"query" => %{"terms" => %{"service.name" => ["checkout", "cart"]}}}},
      {"ket-logs", %{"query" => %{"match" => %{"message" => "order placed"}}}},
      {"ket-logs",
       %{
         "query" => %{
           "match" => %{"message" => %{"query" => "order placed", "operator" => "and"}}
         }
       }},
      {"ket-logs", %{"query" => %{"match_phrase" => %{"message" => "order 1234"}}}},
      {"ket-logs", %{"query" => @range}},
      {"ket-logs",
       %{
         "query" => %{
           "range" => %{
             "@timestamp" => %{
               "gte" => "now-15m/m",
               "lt" => "now",
               "format" => "strict_date_optional_time"
             }
           }
         }
       }},
      {"ket-logs",
       %{
         "query" => %{
           "range" => %{"@timestamp" => %{"gte" => 1_793_491_200_000, "format" => "epoch_millis"}}
         }
       }},
      {"ket-logs", %{"query" => %{"range" => %{"severity_number" => %{"gt" => 9, "lte" => 17}}}}},
      {"ket-logs", %{"query" => %{"exists" => %{"field" => "attributes.order.id"}}}},
      {"ket-logs", %{"query" => %{"term" => %{"attributes.order.id" => "1234"}}}},
      {"ket-logs",
       %{"query" => %{"term" => %{"resource.deployment.environment" => "production"}}}},
      {"ket-logs", %{"query" => %{"prefix" => %{"service.name" => "check"}}}},
      {"ket-logs", %{"query" => %{"wildcard" => %{"service.name" => %{"value" => "ch*k?ut"}}}}},
      {"ket-logs", %{"query" => %{"ids" => %{"values" => ["1793491200000000000"]}}}},
      {"ket-logs",
       %{
         "query" => %{
           "bool" => %{
             "must" => [%{"match" => %{"message" => "order"}}],
             "filter" => [@range, %{"term" => %{"service.name" => "checkout"}}],
             "should" => [
               %{"term" => %{"log.level" => "error"}},
               %{"term" => %{"log.level" => "warn"}}
             ],
             "minimum_should_match" => 1,
             "must_not" => [%{"term" => %{"log.level" => "debug"}}]
           }
         }
       }},
      {"ket-logs",
       %{"query" => %{"bool" => %{"filter" => %{"term" => %{"service.name" => "checkout"}}}}}},
      {"ket-logs",
       %{
         "query" => %{"query_string" => %{"query" => "log.level:error AND service.name:checkout"}}
       }},
      {"ket-logs",
       %{"query" => %{"query_string" => %{"query" => "timeout OR \"card declined\""}}}},
      {"ket-logs",
       %{
         "query" => %{
           "query_string" => %{"query" => "NOT log.level:debug", "analyze_wildcard" => true}
         }
       }},
      {"ket-logs",
       %{
         "query" => %{
           "query_string" => %{"query" => "service.name:check* AND attributes.order.id:*"}
         }
       }},
      {"ket-logs",
       %{
         "query" => %{
           "query_string" => %{"query" => "severity_number:[9 TO 17] -service.name:cart"}
         }
       }},
      {"ket-logs",
       %{"query" => %{"query_string" => %{"query" => "a b", "default_operator" => "AND"}}}},
      {"ket-logs",
       %{"size" => 50, "from" => 50, "sort" => [%{"@timestamp" => %{"order" => "asc"}}]}},
      {"ket-logs",
       %{
         "size" => 500,
         "sort" => [
           %{"@timestamp" => %{"order" => "desc", "unmapped_type" => "boolean"}},
           %{"_doc" => %{"order" => "desc"}}
         ],
         "search_after" => [1_793_491_200_000, "1793491200000000000"]
       }},
      {"ket-logs",
       %{
         "_source" => ["message", "service.*"],
         "docvalue_fields" => [
           %{"field" => "@timestamp", "format" => "strict_date_optional_time"}
         ]
       }},
      {"ket-logs", %{"track_total_hits" => true, "size" => 0}},
      {"ket-logs", %{"track_total_hits" => false, "size" => 5}},
      {"ket-spans",
       %{
         "query" => %{
           "bool" => %{
             "filter" => [
               %{"term" => %{"status.code" => "error"}},
               %{"range" => %{"duration_ms" => %{"gte" => 100}}}
             ]
           }
         }
       }},
      {"ket-spans", %{"query" => %{"term" => %{"attributes.http.request.method" => "POST"}}}},
      {"ket-metrics", %{"query" => %{"term" => %{"metric.name" => "http.server.duration"}}}},
      {"ket-metrics", %{"query" => %{"term" => %{"attributes.http.route" => "/cart"}}}},
      {"ket-events", %{"query" => %{"term" => %{"event" => "$pageview"}}}},
      {"ket-events", %{"query" => %{"term" => %{"properties.plan" => "pro"}}}},
      {"ket-events", %{"query" => %{"query_string" => %{"query" => "pricing"}}}},
      {"ket-requests",
       %{
         "query" => %{
           "bool" => %{
             "filter" => [%{"term" => %{"status" => 500}}, %{"term" => %{"method" => "POST"}}]
           }
         }
       }},
      {"ket-requests",
       %{
         "query" => %{"range" => %{"duration_ms" => %{"gt" => 1000}}},
         "sort" => [%{"duration_ms" => "desc"}]
       }}
    ]
  end

  def aggs do
    hist = %{
      "date_histogram" => %{
        "field" => "@timestamp",
        "fixed_interval" => "5m",
        "min_doc_count" => 0,
        "extended_bounds" => %{"min" => 1_793_484_000_000, "max" => 1_793_491_200_000}
      }
    }

    [
      {"ket-logs", %{"size" => 0, "query" => @range, "aggs" => %{"2" => hist}}},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "h" => %{"date_histogram" => %{"field" => "@timestamp", "calendar_interval" => "1d"}}
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "h" => %{
             "date_histogram" => %{
               "field" => "@timestamp",
               "interval" => "1h",
               "time_zone" => "UTC"
             }
           }
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{"by" => %{"terms" => %{"field" => "service.name", "size" => 5}}}
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "by" => %{
             "terms" => %{
               "field" => "log.level",
               "order" => %{"_key" => "asc"},
               "min_doc_count" => 2
             }
           }
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "by" => %{"terms" => %{"field" => "attributes.order.id", "missing" => "none"}}
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "query" => @range,
         "aggs" => %{
           "2" =>
             Map.put(hist, "aggs", %{
               "3" => %{
                 "terms" => %{
                   "field" => "log.level",
                   "size" => 10,
                   "order" => %{"_count" => "desc"}
                 }
               }
             })
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "f" => %{
             "filters" => %{
               "filters" => %{
                 "errors" => %{"term" => %{"log.level" => "error"}},
                 "all" => %{"match_all" => %{}}
               }
             }
           }
         }
       }},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{"sev" => %{"histogram" => %{"field" => "severity_number", "interval" => 4}}}
       }},
      {"ket-requests",
       %{
         "size" => 0,
         "aggs" => %{
           "r" => %{
             "range" => %{
               "field" => "duration_ms",
               "ranges" => [%{"to" => 100}, %{"from" => 100, "to" => 1000}, %{"from" => 1000}]
             }
           }
         }
       }},
      {"ket-requests",
       %{
         "size" => 0,
         "aggs" => %{
           "avg" => %{"avg" => %{"field" => "duration_ms"}},
           "sum" => %{"sum" => %{"field" => "bytes_out"}},
           "min" => %{"min" => %{"field" => "duration_ms"}},
           "max" => %{"max" => %{"field" => "duration_ms"}},
           "n" => %{"value_count" => %{"field" => "route"}},
           "u" => %{"cardinality" => %{"field" => "route"}},
           "p" => %{"percentiles" => %{"field" => "duration_ms", "percents" => [50, 95, 99]}},
           "s" => %{"stats" => %{"field" => "duration_ms"}}
         }
       }},
      {"ket-requests",
       %{
         "size" => 0,
         "aggs" => %{
           "routes" => %{
             "terms" => %{"field" => "route", "order" => %{"p95" => "desc"}},
             "aggs" => %{"p95" => %{"max" => %{"field" => "duration_ms"}}}
           }
         }
       }},
      {"ket-spans",
       %{
         "size" => 0,
         "aggs" => %{
           "svc" => %{
             "terms" => %{"field" => "service.name"},
             "aggs" => %{
               "top" => %{"top_hits" => %{"size" => 1, "sort" => [%{"duration_ms" => "desc"}]}}
             }
           }
         }
       }},
      {"ket-events",
       %{"size" => 0, "aggs" => %{"events" => %{"terms" => %{"field" => "event"}}}}},
      {"ket-events",
       %{"size" => 0, "aggs" => %{"plans" => %{"terms" => %{"field" => "properties.plan"}}}}},
      {"ket-metrics",
       %{
         "size" => 0,
         "query" => %{"term" => %{"metric.name" => "queue.depth"}},
         "aggs" => %{
           "h" => %{
             "date_histogram" => %{"field" => "@timestamp", "fixed_interval" => "1m"},
             "aggs" => %{"v" => %{"avg" => %{"field" => "value"}}}
           }
         }
       }}
    ]
  end

  # refused: `{index, body, error type}`
  def unsupported do
    [
      {"ket-logs", %{"query" => %{"fuzzy" => %{"message" => "ordr"}}}, "parsing_exception"},
      {"ket-logs", %{"query" => %{"regexp" => %{"service.name" => "ch.*"}}}, "parsing_exception"},
      {"ket-logs", %{"query" => %{"script" => %{"script" => "doc['a'].value > 1"}}},
       "parsing_exception"},
      {"ket-logs", %{"query" => %{"more_like_this" => %{"like" => "x"}}}, "parsing_exception"},
      {"ket-logs", %{"script_fields" => %{"x" => %{"script" => "1"}}}, "parsing_exception"},
      {"ket-logs", %{"suggest" => %{}}, "parsing_exception"},
      {"ket-logs", %{"size" => 0, "aggs" => %{"x" => %{"geohash_grid" => %{"field" => "a"}}}},
       "parsing_exception"},
      {"ket-logs", %{"size" => 0, "aggs" => %{"x" => %{"scripted_metric" => %{}}}},
       "parsing_exception"},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "a" => %{
             "terms" => %{"field" => "service.name"},
             "aggs" => %{
               "b" => %{
                 "terms" => %{"field" => "log.level"},
                 "aggs" => %{"c" => %{"terms" => %{"field" => "trace.id"}}}
               }
             }
           }
         }
       }, "parsing_exception"},
      {"ket-logs", %{"size" => 20_000}, "illegal_argument_exception"},
      {"ket-logs",
       %{
         "size" => 0,
         "aggs" => %{
           "h" => %{
             "date_histogram" => %{
               "field" => "@timestamp",
               "interval" => "1h",
               "time_zone" => "Europe/Rome"
             }
           }
         }
       }, "parsing_exception"}
    ]
  end
end
