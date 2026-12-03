/**
 * Canonical persona MCP product definitions, mirrored from apigee/products/*_tools_mcp.json.
 *
 * The Docker image ships only dist/, server.js and server/, so the server cannot
 * read apigee/products at runtime. tests/products.unit.test.mjs asserts this copy
 * equals the JSON files, so edit the JSON and regenerate rather than hand-editing.
 *
 * Used as the fallback when an MCP product cannot be read from Apigee.
 */
export const DEFAULT_MCP_PRODUCTS = {
  "Enterprise Tools MCP": {
    "name": "Enterprise Tools MCP",
    "displayName": "Enterprise Tools MCP",
    "description": "Engineering & IT: full Customer Service and Business Insights MCP tool access.",
    "approvalType": "auto",
    "attributes": [
      {
        "name": "access",
        "value": "private"
      }
    ],
    "environments": [
      "dev",
      "prod"
    ],
    "payloadOperationGroup": {
      "operationConfigs": [
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/list"
            }
          ],
          "quota": {
            "limit": "10",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/searchCustomers"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getCustomer"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/listCustomerOrders"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getOrderStatus"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getProductPrice"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/createSupportCase"
            }
          ],
          "quota": {
            "limit": "10",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/issueRefund"
            }
          ],
          "quota": {
            "limit": "5",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getRevenueTrends"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getSupportMetrics"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getChurnRisk"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getProductMargins"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/runForecast"
            }
          ],
          "quota": {
            "limit": "2",
            "interval": "1",
            "timeUnit": "minute"
          }
        }
      ]
    }
  },
  "Business Insights Tools MCP": {
    "name": "Business Insights Tools MCP",
    "displayName": "Business Insights Tools MCP",
    "description": "Analysts & Knowledge Workers: aggregated revenue, support metrics, churn cohorts, margins and forecasts. No individual customer records.",
    "approvalType": "auto",
    "attributes": [
      {
        "name": "access",
        "value": "private"
      }
    ],
    "environments": [
      "dev",
      "prod"
    ],
    "payloadOperationGroup": {
      "operationConfigs": [
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/list"
            }
          ],
          "quota": {
            "limit": "10",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getRevenueTrends"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getSupportMetrics"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getChurnRisk"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getProductMargins"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/runForecast"
            }
          ],
          "quota": {
            "limit": "2",
            "interval": "1",
            "timeUnit": "minute"
          }
        }
      ]
    }
  },
  "Customer Service Tools MCP": {
    "name": "Customer Service Tools MCP",
    "displayName": "Customer Service Tools MCP",
    "description": "Customer Support & Sales: look up customers, orders and prices, log cases, refunds (gateway limit $50). No cost or margin data.",
    "approvalType": "auto",
    "attributes": [
      {
        "name": "access",
        "value": "private"
      }
    ],
    "environments": [
      "dev",
      "prod"
    ],
    "payloadOperationGroup": {
      "operationConfigs": [
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/list"
            }
          ],
          "quota": {
            "limit": "10",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/searchCustomers"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getCustomer"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/listCustomerOrders"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getOrderStatus"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/getProductPrice"
            }
          ],
          "quota": {
            "limit": "20",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/createSupportCase"
            }
          ],
          "quota": {
            "limit": "10",
            "interval": "1",
            "timeUnit": "minute"
          }
        },
        {
          "apiSource": "mcp",
          "operations": [
            {
              "operation": "tools/call/issueRefund"
            }
          ],
          "quota": {
            "limit": "5",
            "interval": "1",
            "timeUnit": "minute"
          }
        }
      ]
    }
  }
};
