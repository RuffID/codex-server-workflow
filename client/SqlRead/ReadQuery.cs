#nullable enable
using System.Collections.Generic;
using System.IO;
using Microsoft.SqlServer.TransactSql.ScriptDom;

namespace ServerWorkflow;

/// <summary>Разрешает один запрос к локальным таблицам и представлениям выбранной базы.</summary>
public class ReadQuery : TSqlFragmentVisitor
{
    private bool visitedSelect;
    private bool allowed = true;

    /// <summary>Проверяет весь пакет, включая подзапросы и общие табличные выражения.</summary>
    public static bool IsAllowed(string query)
    {
        if (string.IsNullOrWhiteSpace(query) || query.Length > 8000 || query.Contains('\0'))
        {
            return false;
        }

        TSql160Parser parser = new TSql160Parser(true);
        using StringReader reader = new StringReader(query);
        IList<TSqlParserToken> tokens = parser.GetTokenStream(reader, out IList<ParseError> errors);
        if (errors.Count != 0 || tokens.Count > 2048)
        {
            return false;
        }

        int depth = 0;
        foreach (TSqlParserToken token in tokens)
        {
            switch (token.TokenType)
            {
                case TSqlTokenType.Go:
                case TSqlTokenType.SingleLineComment:
                case TSqlTokenType.MultilineComment:
                case TSqlTokenType.SqlCommandIdentifier:
                    return false;
                case TSqlTokenType.LeftParenthesis:
                    if (++depth > 32)
                    {
                        return false;
                    }
                    break;
                case TSqlTokenType.RightParenthesis:
                    depth--;
                    break;
            }
        }

        TSqlFragment tree = parser.Parse(tokens, out errors);
        if (errors.Count != 0 || tree is not TSqlScript script || script.Batches.Count != 1 ||
            script.Batches[0].Statements.Count != 1 ||
            script.Batches[0].Statements[0] is not SelectStatement select ||
            select.Into != null || select.On != null || select.OptimizerHints.Count != 0)
        {
            return false;
        }

        ReadQuery check = new ReadQuery();
        select.Accept(check);
        return check.visitedSelect && check.allowed;
    }

    /// <summary>Отклоняет незнакомые узлы, внешние источники, подсказки блокировки и вызовы пользовательских функций.</summary>
    public override void Visit(TSqlFragment node)
    {
        switch (node)
        {
            case SelectStatement:
                visitedSelect = true;
                break;
            case SchemaObjectName name when name.Identifiers.Count <= 2:
            case MultiPartIdentifier parts when parts is not SchemaObjectName && parts.Identifiers.Count <= 3:
            case FunctionCall call when call.CallTarget == null && IsReadFunction(call):
            case NamedTableReference table when table.TableHints.Count == 0:
            case WithCtesAndXmlNamespaces or CommonTableExpression or QuerySpecification:
            case QueryDerivedTable or QueryParenthesisExpression or BinaryQueryExpression or ScalarSubquery:
            case SelectScalarExpression or SelectStarExpression or TopRowFilter or OffsetClause:
            case FromClause or QualifiedJoin or UnqualifiedJoin or JoinParenthesisTableReference:
            case WhereClause or GroupByClause or ExpressionGroupingSpecification or HavingClause:
            case OrderByClause or ExpressionWithSortOrder or OverClause or WindowFrameClause or WindowDelimiter:
            case Identifier or IdentifierLiteral or IdentifierOrValueExpression or IdentifierOrScalarExpression or ColumnReferenceExpression:
            case IntegerLiteral or NumericLiteral or RealLiteral or MoneyLiteral or NullLiteral or StringLiteral or MaxLiteral:
            case BooleanComparisonExpression or BooleanBinaryExpression or BooleanIsNullExpression:
            case BooleanNotExpression or BooleanParenthesisExpression or BooleanTernaryExpression:
            case ExistsPredicate or LikePredicate or InPredicate or SubqueryComparisonPredicate:
            case ParenthesisExpression or BinaryExpression or UnaryExpression:
            case SearchedCaseExpression or SimpleCaseExpression or SimpleWhenClause or SearchedWhenClause:
            case CoalesceExpression or NullIfExpression or IIfCall or LeftFunctionCall or RightFunctionCall:
            case SqlDataTypeReference or CastCall or TryCastCall or ConvertCall or TryConvertCall:
                break;
            default:
                allowed = false;
                break;
        }
    }

    /// <summary>Ограничивает вызовы встроенными функциями без изменения состояния.</summary>
    private static bool IsReadFunction(FunctionCall call)
    {
        string name = call.FunctionName.Value.ToUpperInvariant();
        if (name == "DB_NAME")
        {
            return call.Parameters.Count == 0;
        }
        if (name == "OBJECT_NAME")
        {
            return call.Parameters.Count == 1;
        }
        if (name == "OBJECT_ID")
        {
            return call.Parameters.Count is 1 or 2 && call.Parameters[0] is StringLiteral literal &&
                literal.Value.Split('.').Length <= 2;
        }

        return name is
            "COUNT" or "COUNT_BIG" or "SUM" or "AVG" or "MIN" or "MAX" or "STRING_AGG" or
            "ROW_NUMBER" or "RANK" or "DENSE_RANK" or "LAG" or "LEAD" or
            "GETDATE" or "GETUTCDATE" or "SYSDATETIME" or "SYSUTCDATETIME" or
            "DATEADD" or "DATEDIFF" or "DATEDIFF_BIG" or "DATEPART" or "DATENAME" or
            "DAY" or "MONTH" or "YEAR" or "EOMONTH" or "ISNULL" or "ISDATE" or
            "ABS" or "ROUND" or "CEILING" or "FLOOR" or "LEN" or "DATALENGTH" or
            "SUBSTRING" or "CONCAT" or "LOWER" or "UPPER" or "TRIM" or "LTRIM" or "RTRIM" or
            "CHARINDEX" or "REPLACE" or "JSON_VALUE" or "JSON_QUERY" or "ISJSON" or
            "SCHEMA_NAME" or "TYPE_NAME";
    }
}
