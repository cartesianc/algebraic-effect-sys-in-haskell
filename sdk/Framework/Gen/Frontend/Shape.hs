-- handler 方法体的纯结构副本；只保留按表示类型的读取（require、stream）与 rawinput，不求值业务数据或 IO。
-- 读取 @T 与 rawinput 的来源因绑定而异，由 gen 在每个绑定上替换为 effect 方法调用。
module Framework.Gen.Frontend.Shape (shapeHandlers, analyzeModule) where

import Control.Monad (unless, when)
import Data.Data (Data, cast, gmapQ)
import Data.Char (isLower)
import Data.List (nub, (\\))
import Data.Maybe (isJust)
import GHC.Data.FastString (unpackFS)
import Framework.Gen.Frontend.Source (HandlerSource(..), NameUses, TypeUses, nameAtUse, typeAtUse)
import Framework.Gen.Plan (HandlerShape(..), ReadTarget(..))
import Framework.Language.Registration (TypeRef)
import GHC (GhcPs)
import GHC.Hs
import GHC.Types.Name.Occurrence (occNameString)
import GHC.Types.Name (nameModule_maybe, nameOccName)
import GHC.Types.Name.Reader (RdrName(..), rdrNameOcc)
import GHC.Types.SrcLoc (GenLocated(..), SrcSpan(..), srcSpanFile, srcSpanStartCol, srcSpanStartLine, unLoc)
import GHC.Unit.Module (moduleName, moduleNameString)
import GHC.Utils.Outputable (ppr, showSDocUnsafe)

data Environment = Environment
  { contractsModule :: String
  , handlerMethods :: [(String, String)]
  , imports :: [ImportDecl GhcPs]
  , resolvedUses :: NameUses
  , resolvedTypes :: TypeUses
  , hasImplicitPrelude :: Bool
  -- 当前所在的 handler 类，用于诊断。
  , ownerClass :: Maybe String
  }

-- 形状阶段：分析 Handlers.hs 中各 handler 的方法体。RebindableSyntax 下 do 不按标准语义展开，不分析。
shapeHandlers :: String -> [(String, String)] -> HandlerSource -> Either String [(String, HandlerShape)]
shapeHandlers namespace handlers source = do
  analyzed <- analyzeModule namespace handlers source
  if handlerRebindable source && any ((/= NoReads) . snd) analyzed
    then Left "Effect structure analysis does not support RebindableSyntax; use standard Haskell in handler bodies"
    else pure analyzed

-- 先记录读取目标与分支结构，组合时再按每次绑定解析为方法调用。
-- handler 不能调用其他 handler：组合只经注册的 Input、demands 与 AST。
-- 实现身份：handler 只写作 instance XxxLayer m => XxxHandler m，每个 handler 类恰好一份。生成入口在
-- gen 的 wrapper 类型上调用方法，GHC 选中的只能是这份泛型实现；具体类型上的实例（例如 XxxHandler IO）
-- 不会被入口选中，却会让 gen 分析到另一份方法体，因此在生成前拒绝，并给出源码位置。
analyzeModule
  :: String -> [(String, String)] -> HandlerSource
  -> Either String [(String, HandlerShape)]
analyzeModule namespace handlers source = do
  unless (length (nub (map snd handlers)) == length handlers) $
    Left "Structure analysis needs distinct handler names"
  located <- concat <$> mapM instanceShapes (hsmodDecls parsed)
  let owners = map fst located
  case owners \\ nub owners of
    owner : _ -> Left ("Handler class " ++ owner ++ " has more than one instance ("
      ++ unwords [at | (other, (at, _)) <- located, other == owner]
      ++ "); write exactly one `instance " ++ layerOf owner ++ " m => " ++ owner ++ " m`")
    [] -> pure (concatMap (snd . snd) located)
  where
    parsed = handlerModule source
    environment = Environment (namespace ++ ".Generated.Effects") handlers
      (map unLoc (hsmodImports parsed)) (handlerNames source) (handlerTypes source) (handlerImplicitPrelude source) Nothing
    instanceShapes declared@(L _ (InstD _ (ClsInstD _ declaration))) =
      case classIdentifier headType of
        Just identifier
          | let owner = identifierName identifier
          , owner `elem` map fst handlers ->
              if not (imported environment [contractsModule environment] Nothing identifier)
                then Left ("Cannot resolve handler class " ++ owner
                  ++ "; import " ++ contractsModule environment ++ " directly for structure analysis")
              else case classArguments headType of
                [argument] | typeVariable argument -> do
                  shapes <- concat <$> mapM (methodShape owner) (cid_binds declaration)
                  pure [(owner, (location declared, shapes))]
                arguments -> Left (location declared ++ ": instance " ++ owner ++ " "
                  ++ unwords (map (showSDocUnsafe . ppr) arguments)
                  ++ " is not a handler implementation; the generated entries never select it, but structure analysis"
                  ++ " would read its body. Write the handler once as `instance " ++ layerOf owner ++ " m => "
                  ++ owner ++ " m`")
        _ -> pure []
      where headType = sig_body (unLoc (cid_poly_ty declaration))
    instanceShapes _ = pure []
    layerOf owner = take (length owner - length "Handler") owner ++ "Layer"
    location declared = case getLocA declared of
      RealSrcSpan span' _ -> map slash (unpackFS (srcSpanFile span'))
        ++ ":" ++ show (srcSpanStartLine span') ++ ":" ++ show (srcSpanStartCol span')
      _ -> "Handlers.hs"
    slash '\\' = '/'
    slash character = character
    methodShape owner (L _ FunBind {fun_id = identifier, fun_matches = matches})
      | (owner, method) `elem` handlers = do
          result <- prefixError method (shapeMatches environment {ownerClass = Just owner} matches)
          pure [(method, result)]
      where method = identifierName (unLoc identifier)
    methodShape _ _ = pure []

prefixError :: String -> Either String value -> Either String value
prefixError location = either (Left . (("Cannot analyze " ++ location ++ ": ") ++)) Right

-- 实例头的类型实参，按书写顺序。
classArguments :: LHsType GhcPs -> [LHsType GhcPs]
classArguments located = case unLoc located of
  HsQualTy {hst_body = body} -> classArguments body
  HsForAllTy {hst_body = body} -> classArguments body
  HsParTy _ body -> classArguments body
  HsAppTy _ function argument -> classArguments function ++ [argument]
  _ -> []

typeVariable :: LHsType GhcPs -> Bool
typeVariable located = case unLoc located of
  HsParTy _ body -> typeVariable body
  HsTyVar _ _ identifier -> case occNameString (rdrNameOcc (unLoc identifier)) of
    first : _ -> isLower first || first == '_'
    [] -> False
  _ -> False

classIdentifier :: LHsType GhcPs -> Maybe RdrName
classIdentifier located = case unLoc located of
  HsQualTy {hst_body = body} -> classIdentifier body
  HsForAllTy {hst_body = body} -> classIdentifier body
  HsParTy _ body -> classIdentifier body
  HsAppTy _ function _ -> classIdentifier function
  HsTyVar _ _ identifier -> Just (unLoc identifier)
  _ -> Nothing

identifierName :: RdrName -> String
identifierName = occNameString . rdrNameOcc

data MethodReference = RequireRef | StreamRef | RawRef | HandlerRef String

-- GHC 在使用位置确定定义。重导出保留 SDK 定义；局部绑定（包括 RecordWildCards）有自己的 Name。
methodReference :: Environment -> LocatedN RdrName -> Maybe MethodReference
methodReference environment identifier = do
  resolved <- nameAtUse (resolvedUses environment) identifier
  owner <- moduleNameString . moduleName <$> nameModule_maybe resolved
  let name = occNameString (nameOccName resolved)
  case (owner, name) of
    ("Framework.Language.Handler", "require") -> Just RequireRef
    ("Framework.Language.Handler", "stream") -> Just StreamRef
    ("Framework.Language.Handler", "rawinput") -> Just RawRef
    _ | owner == contractsModule environment && name `elem` map snd (handlerMethods environment) -> Just (HandlerRef name)
      | otherwise -> Nothing

demandCall :: Environment -> (TypeRef -> ReadTarget) -> LHsWcType GhcPs -> Either String HandlerShape
demandCall environment target argument =
  case typeAtUse (resolvedTypes environment) argument of
    Just representation -> pure (ReadFrom (target representation))
    Nothing -> Left ("cannot resolve asset representation " ++ showSDocUnsafe (ppr (hswc_body argument)))

-- handler 之间不直接调用：被调用的 handler 不经 effect 入口，Input、驱动和错误位置都会丢失。
directCall :: Environment -> MethodReference -> Either String HandlerShape
directCall environment reference = case reference of
  RequireRef -> Left "require needs an explicit representation type, e.g. require @PageURL"
  StreamRef -> Left "stream needs an explicit representation type, e.g. stream @Line"
  HandlerRef method -> Left ("handler " ++ maybe "" (++ " ") (ownerClass environment) ++ "calls handler " ++ method
    ++ " directly; compose handlers through effect registrations (Input, demands) and the AST")
  RawRef -> pure (ReadFrom RawInput)

imported :: Environment -> [String] -> Maybe String -> RdrName -> Bool
imported environment modules owner identifier = case identifier of
  Unqual _ -> any (matches Nothing) (imports environment) || implicitPrelude
  Qual qualifier _ -> any (matches (Just (moduleNameString qualifier))) (imports environment)
  _ -> False
  where
    name = identifierName identifier
    implicitPrelude = hasImplicitPrelude environment && "Prelude" `elem` modules
      && not (any ((== "Prelude") . moduleNameString . unLoc . ideclName) (imports environment))
    matches qualifier declaration =
      moduleNameString (unLoc (ideclName declaration)) `elem` modules
      && case qualifier of
        Nothing -> ideclQualified declaration == NotQualified && allows declaration
        Just selected -> selected == maybe (moduleNameString (unLoc (ideclName declaration)))
          (moduleNameString . unLoc) (ideclAs declaration) && allows declaration
    allows declaration = case ideclImportList declaration of
      Nothing -> True
      Just (interpretation, entries) ->
        let listed = any (includes . unLoc) (unLoc entries)
        in case interpretation of Exactly -> listed; EverythingBut -> not listed
    includes (IEVar _ wrapped _) = wrappedName wrapped == name
    includes (IEThingAbs _ wrapped _) = wrappedName wrapped == name
    includes (IEThingAll _ wrapped _) = wrappedName wrapped == name || Just (wrappedName wrapped) == owner
    includes (IEThingWith _ wrapped _ members _) = wrappedName wrapped == name
      || any ((== name) . wrappedName) members
    includes _ = False

wrappedName :: LIEWrappedName GhcPs -> String
wrappedName located = case unLoc located of
  IEName _ identifier -> identifierName (unLoc identifier)
  IEDefault _ identifier -> identifierName (unLoc identifier)
  IEPattern _ identifier -> identifierName (unLoc identifier)
  IEType _ identifier -> identifierName (unLoc identifier)

-- 解析树决定业务表达式的控制流；只在变量出现的位置查询重命名结果。
hasReference :: Data value => Environment -> value -> Bool
hasReference environment value
  | Just (HsVar _ identifier) <- (cast value :: Maybe (HsExpr GhcPs)) =
      isJust (methodReference environment identifier)
  | otherwise = or (gmapQ (hasReference environment) value)

rejectReferences :: Data value => Environment -> String -> value -> Either String ()
rejectReferences environment description value =
  when (hasReference environment value) $
    Left (description ++ "; bind the asset with require before using it")

sequenceShape :: [HandlerShape] -> HandlerShape
sequenceShape shapes = case concatMap flatten shapes of
  [] -> NoReads
  [shape] -> shape
  remaining -> ReadSequence remaining
  where flatten NoReads = []; flatten (ReadSequence children) = children; flatten shape = [shape]

choiceShape :: [HandlerShape] -> HandlerShape
choiceShape [] = NoReads
choiceShape [shape] = shape
choiceShape shapes | all (== NoReads) shapes = NoReads
choiceShape shapes = ReadChoice shapes

shapeMatches :: Environment -> MatchGroup GhcPs (LHsExpr GhcPs) -> Either String HandlerShape
shapeMatches environment MG {mg_alts = alternatives} =
  choiceShape <$> mapM (shapeMatch environment . unLoc) (unLoc alternatives)

shapeMatch :: Environment -> Match GhcPs (LHsExpr GhcPs) -> Either String HandlerShape
shapeMatch environment Match {m_pats = patterns, m_grhss = rhss} = do
  rejectReferences environment "effect reference in a pattern" (unLoc patterns)
  shapeRhss environment rhss

shapeRhss :: Environment -> GRHSs GhcPs (LHsExpr GhcPs) -> Either String HandlerShape
shapeRhss environment GRHSs {grhssGRHSs = rhss, grhssLocalBinds = bindings} = do
  rejectReferences environment "effect reference in a where binding" bindings
  choiceShape <$> mapM (shapeGuarded environment . unLoc) rhss

shapeGuarded :: Environment -> GRHS GhcPs (LHsExpr GhcPs) -> Either String HandlerShape
shapeGuarded environment (GRHS _ guards body) = do
  when (hasReference environment guards) $
    Left "effect reference in a guard; bind the Context before the branch"
  shapeExpression environment body

shapeStatements :: Environment -> [ExprLStmt GhcPs] -> Either String HandlerShape
shapeStatements environment statements = sequenceShape <$> mapM analyze statements
  where
    analyze :: ExprLStmt GhcPs -> Either String HandlerShape
    analyze statement = case unLoc statement of
      BindStmt _ pattern' body -> do
        rejectReferences environment "effect reference in a binding pattern" pattern'
        shapeExpression environment body
      BodyStmt _ body _ _ -> shapeExpression environment body
      LastStmt _ body _ _ -> shapeExpression environment body
      LetStmt _ bindings -> do
        rejectReferences environment "effect reference in a let binding" bindings
        pure NoReads
      other -> rejectReferences environment "unsupported effect statement" other >> pure NoReads

shapeExpression :: Environment -> LHsExpr GhcPs -> Either String HandlerShape
shapeExpression environment located
  | not (hasReference environment located) = pure NoReads
  | otherwise = case unLoc located of
      HsVar _ identifier -> maybe unsupported (directCall environment)
        (methodReference environment identifier)
      HsPar _ body -> shapeExpression environment body
      HsAppType _ (L _ (HsVar _ identifier)) argument
        | Just RequireRef <- methodReference environment identifier -> demandCall environment AssetValue argument
        | Just StreamRef <- methodReference environment identifier -> demandCall environment AssetHistory argument
      HsAppType _ body _ -> shapeExpression environment body
      ExprWithTySig _ body _ -> shapeExpression environment body
      HsPragE _ _ body -> shapeExpression environment body
      HsDo _ (DoExpr Nothing) statements -> shapeStatements environment (unLoc statements)
      HsIf _ condition yes no -> do
        rejectReferences environment "effect reference in an if condition" condition
        choiceShape <$> mapM (shapeExpression environment) [yes, no]
      HsCase _ value alternatives -> do
        rejectReferences environment "effect reference in a case scrutinee" value
        shapeMatches environment alternatives
      HsMultiIf _ alternatives -> choiceShape <$> mapM (shapeGuarded environment . unLoc) alternatives
      HsLet _ bindings body -> do
        rejectReferences environment "effect reference in a let binding" bindings
        shapeExpression environment body
      HsApp {} -> uncurry (shapeApplication environment) (application located)
      OpApp _ left operator right -> do
        -- GHC parser 尚未根据导入 fixity 重关联；混合 operator 必须显式括号化。
        let operators = operatorSpine located
        unless (length (nub operators) <= 1 && not (operators == replicate (length operators) "$" && length operators > 1)) $
          Left "parenthesize mixed effect operators before structure analysis"
        if known environment "$" operator
          then let (function, arguments) = application left
            in shapeApplication environment function (arguments ++ [right])
          else shapeApplication environment operator [left, right]
      _ -> unsupported
  where
    unsupported = Left "unsupported use of require/stream/rawinput; bind it in a do statement, or use if/case or a supported combinator"

application :: LHsExpr GhcPs -> (LHsExpr GhcPs, [LHsExpr GhcPs])
application expression = case unLoc expression of
  HsApp _ function argument -> let (head', arguments) = application function in (head', arguments ++ [argument])
  HsPar _ body -> application body
  HsAppType _ body _ -> application body
  _ -> (expression, [])

operatorSpine :: LHsExpr GhcPs -> [String]
operatorSpine expression = case unLoc expression of
  OpApp _ left operator right -> operatorSpine left ++ maybe [] pure (variableName operator) ++ operatorSpine right
  _ -> []

variableName :: LHsExpr GhcPs -> Maybe String
variableName expression = case unLoc expression of
  HsVar _ identifier -> Just (identifierName (unLoc identifier))
  HsPar _ body -> variableName body
  _ -> Nothing

known :: Environment -> String -> LHsExpr GhcPs -> Bool
known environment expected expression = case unLoc expression of
  HsVar _ identifier -> identifierName (unLoc identifier) == expected
    && isJust (nameAtUse (resolvedUses environment) identifier >>= nameModule_maybe)
    && imported environment modules owner (unLoc identifier)
  HsPar _ body -> known environment expected body
  HsAppType _ body _ -> known environment expected body
  _ -> False
  where
    (modules, owner)
      | expected == "catchError" = (["Control.Monad.Except", "Control.Monad.Error.Class"], Just "MonadError")
      | expected `elem` ["when", "unless", "replicateM_"] = (["Control.Monad"], Nothing)
      | expected == "void" = (["Control.Monad", "Data.Functor"], Nothing)
      | expected == "forM_" = (["Control.Monad", "Data.Foldable"], Nothing)
      | expected == "mapM_" = (["Control.Monad", "Data.Foldable", "Prelude"], Nothing)
      | expected `elem` [">>", ">>=", "=<<"] = (["Prelude", "Control.Monad"], Just "Monad")
      | expected `elem` ["<*>", "<*", "*>"] = (["Prelude", "Control.Applicative"], Just "Applicative")
      | expected `elem` ["<$>", "<$"] = (["Prelude", "Data.Functor"], Just "Functor")
      | otherwise = (["Prelude", "Data.Either", "Data.Maybe"], Nothing)

shapeApplication :: Environment -> LHsExpr GhcPs -> [LHsExpr GhcPs] -> Either String HandlerShape
shapeApplication environment function arguments = case arguments of
  [left, right] | is ">>" || is "*>" || is "<*" || is "<*>" -> serial [left, right]
  [action, continuation] | is ">>=" -> combine action continuation
  [continuation, action] | is "=<<" -> combine action continuation
  [action, recovery] | is "catchError" -> do
    body <- shapeExpression environment action
    handler <- shapeContinuation environment recovery
    pure (ReadRecover body handler)
  [condition, action] | is "when" || is "unless" -> do
    rejectReferences environment "effect reference in a condition" condition
    choiceShape . (NoReads :) . pure <$> shapeExpression environment action
  [value, action] | is "<$>" || is "<$" -> do
    rejectReferences environment "effect reference in a pure mapping function/value" value
    shapeExpression environment action
  [action] | is "void" -> shapeExpression environment action
  [left, right, value] | is "either" -> do
    rejectReferences environment "effect reference in an either scrutinee" value
    choiceShape <$> mapM (shapeContinuation environment) [left, right]
  [fallback, branch, value] | is "maybe" -> do
    rejectReferences environment "effect reference in a maybe scrutinee" value
    left <- shapeExpression environment fallback
    right <- shapeContinuation environment branch
    pure (choiceShape [left, right])
  _ -> Left ("unsupported higher-order effect composition"
    ++ maybe "" (": " ++) (variableName function)
    ++ "; use explicit registered calls and do/if/case (effect loops need a repetition contract)")
  where
    is name = known environment name function
    serial expressions = sequenceShape <$> mapM (shapeExpression environment) expressions
    combine action continuation = do
      first <- shapeExpression environment action
      next <- shapeContinuation environment continuation
      pure (sequenceShape [first, next])

shapeContinuation :: Environment -> LHsExpr GhcPs -> Either String HandlerShape
shapeContinuation environment expression
  | not (hasReference environment expression) = pure NoReads
  | otherwise = case unLoc expression of
      HsLam _ _ matches -> shapeMatches environment matches
      HsPar _ body -> shapeContinuation environment body
      _ -> Left "effect continuation must be an explicit lambda/case; do not pass it through a higher-order function"
