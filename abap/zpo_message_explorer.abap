*&---------------------------------------------------------------------*
*& Report ZPO_MESSAGE_EXPLORER
*&---------------------------------------------------------------------*
*& SAP PO Message Explorer (ABAP 7.50, ECC). See SPEC_abap_po_message_explorer.md
*&
*& NOT YET COMPILED OR TESTED against a real system: expect small syntax
*& fixes on first activation in ADT.
*&
*& Setup:
*&  - Create as a local report ($TMP) in ADT, paste this whole file.
*&  - SM59: HTTP destination type G named POQ_DOWNLOAD: PO host/port, SSL active,
*&    logon credentials (basic) stored there, leave the path prefix EMPTY
*&    (the SOAP path is the constant gc_path below).
*&  - STRUST: import the PO server certificate chain into the SSL client
*&    (Standard) PSE.
*&  - Run in dialog (SAP GUI): files are written to a folder on the user's PC.
*&
*& Flow: ICO + time range filter in PO -> for each candidate fetch the FIRST
*& logged payload version, one message at a time -> local case-insensitive
*& literal search -> save only matching payloads. Blank text = save all.
*& Payload contents and passwords are never logged or shown in messages.
*&---------------------------------------------------------------------*
REPORT zrh_pa_log_poq.

CONSTANTS:
  gc_destination TYPE rfcdest VALUE 'POQ_DOWNLOAD',
  gc_path        TYPE string  VALUE '/AdapterMessageMonitoring/ssl?style=document'.

TYPES:
  BEGIN OF ty_flow,
    name TYPE string,
    id   TYPE string,
  END OF ty_flow,
  ty_flows TYPE STANDARD TABLE OF ty_flow WITH DEFAULT KEY,
  BEGIN OF ty_message,
    key          TYPE string,
    reference_id TYPE string,
    message_id   TYPE string,
    start_time   TYPE string,
    version      TYPE string,
  END OF ty_message,
  ty_messages TYPE STANDARD TABLE OF ty_message WITH DEFAULT KEY,
  ty_xstrings TYPE STANDARD TABLE OF xstring WITH DEFAULT KEY,
  BEGIN OF ty_result,
    message_key  TYPE string,
    reference_id TYPE string,
    message_id   TYPE string,
    start_time   TYPE string,
    file_name    TYPE string,
    status       TYPE string,
    error        TYPE string,
  END OF ty_result,
  ty_results TYPE STANDARD TABLE OF ty_result WITH DEFAULT KEY,
  BEGIN OF ty_summary,
    candidates TYPE i,
    matched    TYPE i,
    saved      TYPE i,
    errors     TYPE i,
  END OF ty_summary.

*----------------------------------------------------------------------*
* Selection screen
*----------------------------------------------------------------------*
SELECTION-SCREEN BEGIN OF BLOCK b1 WITH FRAME TITLE t_b1.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_ico FOR FIELD p_ico.
PARAMETERS p_ico TYPE c LENGTH 255 LOWER CASE OBLIGATORY VISIBLE LENGTH 60.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_from FOR FIELD p_dfrom.
PARAMETERS: p_dfrom TYPE d DEFAULT sy-datum OBLIGATORY,
            p_tfrom TYPE t DEFAULT '000000' OBLIGATORY.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_to FOR FIELD p_dto.
PARAMETERS: p_dto TYPE d DEFAULT sy-datum OBLIGATORY,
            p_tto TYPE t DEFAULT '235959' OBLIGATORY.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_text FOR FIELD p_text.
PARAMETERS p_text TYPE string LOWER CASE VISIBLE LENGTH 60.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_max FOR FIELD p_max.
PARAMETERS p_max TYPE i DEFAULT 100 OBLIGATORY.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN BEGIN OF LINE.
SELECTION-SCREEN COMMENT 1(22) c_dir FOR FIELD p_dir.
PARAMETERS p_dir TYPE string LOWER CASE OBLIGATORY VISIBLE LENGTH 60.
SELECTION-SCREEN END OF LINE.
SELECTION-SCREEN END OF BLOCK b1.
SELECTION-SCREEN BEGIN OF BLOCK b2 WITH FRAME TITLE t_b2.
SELECTION-SCREEN COMMENT /1(79) c_h1.
SELECTION-SCREEN COMMENT /1(79) c_h2.
SELECTION-SCREEN COMMENT /1(79) c_h3.
SELECTION-SCREEN END OF BLOCK b2.

*----------------------------------------------------------------------*
* Exception
*----------------------------------------------------------------------*
CLASS lcx_po DEFINITION FINAL INHERITING FROM cx_static_check.
  PUBLIC SECTION.
    DATA text TYPE string READ-ONLY.
    METHODS constructor IMPORTING text TYPE string.
    METHODS if_message~get_text REDEFINITION.
ENDCLASS.

CLASS lcx_po IMPLEMENTATION.
  METHOD constructor.
    super->constructor( ).
    me->text = text.
  ENDMETHOD.
  METHOD if_message~get_text.
    result = text.
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* Abstractions (allow fakes in unit tests)
*----------------------------------------------------------------------*
INTERFACE lif_po_gateway.
  METHODS get_flows
    RETURNING VALUE(flows) TYPE ty_flows
    RAISING   lcx_po.
  METHODS get_messages
    IMPORTING iv_ico_id       TYPE string
              iv_from         TYPE string
              iv_to           TYPE string
              iv_max          TYPE i
    RETURNING VALUE(messages) TYPE ty_messages
    RAISING   lcx_po.
  METHODS get_payload
    IMPORTING iv_key         TYPE string
              iv_version     TYPE string
    RETURNING VALUE(payload) TYPE xstring
    RAISING   lcx_po.
ENDINTERFACE.

INTERFACE lif_file_sink.
  METHODS exists
    IMPORTING file_name     TYPE string
    RETURNING VALUE(result) TYPE abap_bool
    RAISING   lcx_po.
  METHODS save
    IMPORTING file_name TYPE string
              content   TYPE xstring
    RAISING   lcx_po.
ENDINTERFACE.

*----------------------------------------------------------------------*
* XML helpers (iXML DOM for the small SOAP responses)
*----------------------------------------------------------------------*
CLASS lcl_xml DEFINITION FINAL.
  PUBLIC SECTION.
    CONSTANTS:
      c_soap TYPE string VALUE 'http://schemas.xmlsoap.org/soap/envelope/',
      c_op   TYPE string VALUE 'urn:AdapterMessageMonitoringVi',
      c_data TYPE string VALUE 'urn:com.sap.aii.mdt.server.adapterframework.ws',
      c_java TYPE string VALUE 'urn:java/lang',
      c_xi   TYPE string VALUE 'http://sap.com/xi/XI/Message/30',
      c_xsi  TYPE string VALUE 'http://www.w3.org/2001/XMLSchema-instance'.
    CLASS-METHODS parse
      IMPORTING xml             TYPE xstring
      RETURNING VALUE(document) TYPE REF TO if_ixml_document
      RAISING   lcx_po.
    CLASS-METHODS child
      IMPORTING parent       TYPE REF TO if_ixml_element
                name         TYPE string
      RETURNING VALUE(child) TYPE REF TO if_ixml_element.
    CLASS-METHODS child_text
      IMPORTING parent      TYPE REF TO if_ixml_element
                name        TYPE string
      RETURNING VALUE(text) TYPE string.
    CLASS-METHODS xml_escape
      IMPORTING value         TYPE string
      RETURNING VALUE(result) TYPE string.
ENDCLASS.

CLASS lcl_xml IMPLEMENTATION.
  METHOD parse.
    DATA(lo_ixml) = cl_ixml=>create( ).
    document = lo_ixml->create_document( ).
    DATA(lo_factory) = lo_ixml->create_stream_factory( ).
    DATA(lo_stream) = lo_factory->create_istream_xstring( xml ).
    DATA(lo_parser) = lo_ixml->create_parser( stream_factory = lo_factory
                                              istream        = lo_stream
                                              document       = document ).
    IF lo_parser->parse( ) <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Response is not valid XML. Check the endpoint and destination.`.
    ENDIF.
  ENDMETHOD.

  METHOD child.
    " depth 1 = direct children only; all PO data elements are in the data namespace
    child = parent->find_from_name_ns( name = name uri = c_data depth = 1 ).
  ENDMETHOD.

  METHOD child_text.
    DATA(lo_child) = child( parent = parent name = name ).
    IF lo_child IS BOUND.
      text = lo_child->get_value( ).
    ENDIF.
  ENDMETHOD.

  METHOD xml_escape.
    result = escape( val = value format = cl_abap_format=>e_xml_text ).
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* File naming (same scheme as sap_po_download.py)
*----------------------------------------------------------------------*
CLASS lcl_file_namer DEFINITION FINAL.
  PUBLIC SECTION.
    CLASS-METHODS sanitize
      IMPORTING value         TYPE string
      RETURNING VALUE(result) TYPE string.
    CLASS-METHODS message_stem
      IMPORTING is_message  TYPE ty_message
                iv_scenario TYPE string
      RETURNING VALUE(stem) TYPE string.
    CLASS-METHODS unique_name
      IMPORTING iv_stem     TYPE string
                io_sink     TYPE REF TO lif_file_sink
      RETURNING VALUE(name) TYPE string
      RAISING   lcx_po.
ENDCLASS.

CLASS lcl_file_namer IMPLEMENTATION.
  METHOD sanitize.
    result = value.
    REPLACE ALL OCCURRENCES OF REGEX '[[:cntrl:]<>:"/\\|?*]' IN result WITH '_'.
    IF strlen( result ) > 120.
      result = result(120).
    ENDIF.
    REPLACE ALL OCCURRENCES OF REGEX '^[ .]+|[ .]+$' IN result WITH ''.

    DATA(lv_base) = result.
    FIND FIRST OCCURRENCE OF '.' IN result MATCH OFFSET DATA(lv_off).
    IF sy-subrc = 0.
      lv_base = substring( val = result len = lv_off ).
    ENDIF.
    lv_base = replace( val = lv_base regex = '\s+$' with = '' ).
    IF matches( val   = lv_base
                regex = 'CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(COM|LPT)[1-9]'
                case  = abap_false ).
      result = |_{ result }|.
    ENDIF.
    IF result IS INITIAL.
      result = `scenario`.
    ENDIF.
  ENDMETHOD.

  METHOD message_stem.
    DATA(lv_pair_id) = condense( is_message-reference_id ).
    IF lv_pair_id IS INITIAL.
      lv_pair_id = condense( is_message-message_id ).
    ENDIF.
    IF lv_pair_id IS INITIAL.
      lv_pair_id = is_message-key.
    ENDIF.

    " startTime exactly as returned by SAP PO, no timezone conversion
    DATA(lv_start) = condense( is_message-start_time ).
    DATA(lv_stamp) = `unknown-start`.
    FIND REGEX '^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})'
         IN lv_start
         SUBMATCHES DATA(lv_y) DATA(lv_m) DATA(lv_d) DATA(lv_hh) DATA(lv_mm) DATA(lv_ss).
    IF sy-subrc = 0.
      lv_stamp = |{ lv_y }{ lv_m }{ lv_d }_{ lv_hh }{ lv_mm }{ lv_ss }|.
    ENDIF.
    stem = |Msg{ sanitize( lv_pair_id ) }_{ iv_scenario }_{ lv_stamp }|.
  ENDMETHOD.

  METHOD unique_name.
    DATA lv_n TYPE i VALUE 1.
    name = |{ iv_stem }.xml|.
    WHILE io_sink->exists( name ) = abap_true.
      lv_n = lv_n + 1.
      name = |{ iv_stem }_{ lv_n }.xml|.
    ENDWHILE.
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* Payload parser: plain XML or MIME multipart -> business XML parts
*----------------------------------------------------------------------*
CLASS lcl_payload_parser DEFINITION FINAL.
  PUBLIC SECTION.
    CLASS-METHODS parse
      IMPORTING raw          TYPE xstring
      RETURNING VALUE(parts) TYPE ty_xstrings
      RAISING   lcx_po.
  PRIVATE SECTION.
    CLASS-METHODS is_xml
      IMPORTING content       TYPE xstring
      RETURNING VALUE(result) TYPE abap_bool.
    CLASS-METHODS is_xi_control
      IMPORTING content       TYPE xstring
      RETURNING VALUE(result) TYPE abap_bool.
    CLASS-METHODS to_latin1
      IMPORTING raw         TYPE xstring
      RETURNING VALUE(text) TYPE string.
    CLASS-METHODS from_latin1
      IMPORTING text       TYPE string
      RETURNING VALUE(raw) TYPE xstring.
    CLASS-METHODS decode_part
      IMPORTING iv_chunk       TYPE string
      RETURNING VALUE(content) TYPE xstring
      RAISING   lcx_po.
ENDCLASS.

CLASS lcl_payload_parser IMPLEMENTATION.
  METHOD parse.
    IF raw IS INITIAL.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `PO returned an empty payload.`.
    ENDIF.

    IF is_xml( raw ) = abap_true.
      IF is_xi_control( raw ) = abap_true.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Received an XI control envelope without its business payload.`.
      ENDIF.
      APPEND raw TO parts.
      RETURN.
    ENDIF.

    " MIME: bytes are mapped 1:1 to characters (ISO-8859-1) and mapped back later
    DATA(lv_text) = to_latin1( raw ).
    SHIFT lv_text LEFT DELETING LEADING cl_abap_char_utilities=>cr_lf.

    DATA lv_boundary TYPE string.
    IF lv_text CP '--*'.
      " body only: the first line is the delimiter
      SPLIT lv_text AT cl_abap_char_utilities=>newline INTO DATA(lv_first) DATA(lv_rest).
      lv_boundary = replace( val   = substring( val = lv_first off = 2 )
                             regex = '\s+$'
                             with  = '' ).
    ELSE.
      " MIME headers first: the boundary is a parameter of the Content-Type header
      DATA(lv_head_end) = find( val = lv_text sub = |\r\n\r\n| ).
      IF lv_head_end = -1.
        lv_head_end = find( val = lv_text sub = |\n\n| ).
      ENDIF.
      IF lv_head_end = -1.
        lv_head_end = nmin( val1 = strlen( lv_text ) val2 = 2000 ).
      ENDIF.
      DATA(lv_headers) = substring( val = lv_text len = lv_head_end ).
      FIND REGEX 'boundary\s*=\s*"?([^";\r\n]+)' IN lv_headers
           IGNORING CASE SUBMATCHES lv_boundary.
      IF sy-subrc <> 0.
        "RAISE EXCEPTION NEW lcx_po( `Payload is neither XML nor a recognized MIME multipart message.` ).
      ENDIF.
      lv_boundary = replace( val = lv_boundary regex = '\s+$' with = '' ).
    ENDIF.

    FIND REGEX `^[A-Za-z0-9'()+_,./:=? -]{1,70}$` IN lv_boundary.
    IF sy-subrc <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Unrecognized MIME boundary in payload.`.
    ENDIF.
    DATA(lv_delimiter) = |--{ lv_boundary }|.
    IF find( val = lv_text sub = |{ lv_delimiter }--| ) = -1.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Malformed or truncated MIME message; XML was not exported.`.
    ENDIF.

    DATA lt_chunks TYPE string_table.
    SPLIT lv_text AT lv_delimiter INTO TABLE lt_chunks.
    LOOP AT lt_chunks INTO DATA(lv_chunk) FROM 2.
      IF lv_chunk CP '--*'.
        EXIT. " closing delimiter
      ENDIF.
      DATA(lv_content) = decode_part( lv_chunk ).
      IF lv_content IS INITIAL.
        CONTINUE.
      ENDIF.
      IF is_xml( lv_content ) = abap_true.
        IF is_xi_control( lv_content ) = abap_false.
          APPEND lv_content TO parts.
        ENDIF.
      ENDIF.
    ENDLOOP.

    IF parts IS INITIAL.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `No business XML parts found; the version may contain JSON/binary data.`.
    ENDIF.
  ENDMETHOD.

  METHOD decode_part.
    " Returns the decoded body. Non-XML parts are returned as-is and skipped
    " by the caller, unless they are XML-typed (then they must be well-formed).
    DATA(lv_chunk) = iv_chunk.
    IF lv_chunk CP |\r\n*|.
      lv_chunk = substring( val = lv_chunk off = 2 ).
    ELSEIF lv_chunk CP |\n*|.
      lv_chunk = substring( val = lv_chunk off = 1 ).
    ENDIF.

    DATA lv_headers TYPE string.
    DATA lv_body TYPE string.
    IF lv_chunk CP |\r\n*|.
      lv_body = substring( val = lv_chunk off = 2 ).
    ELSEIF lv_chunk CP |\n*|.
      lv_body = substring( val = lv_chunk off = 1 ).
    ELSE.
      DATA(lv_pos) = find( val = lv_chunk sub = |\r\n\r\n| ).
      DATA(lv_skip) = 4.
      IF lv_pos = -1.
        lv_pos = find( val = lv_chunk sub = |\n\n| ).
        lv_skip = 2.
      ENDIF.
      IF lv_pos = -1.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Malformed MIME part; XML was not exported.`.
      ENDIF.
      lv_headers = to_lower( substring( val = lv_chunk len = lv_pos ) ).
      lv_body = substring( val = lv_chunk off = lv_pos + lv_skip ).
    ENDIF.

    " drop the line break that belongs to the next delimiter
    IF lv_body CP |*\r\n|.
      lv_body = substring( val = lv_body len = strlen( lv_body ) - 2 ).
    ELSEIF lv_body CP |*\n|.
      lv_body = substring( val = lv_body len = strlen( lv_body ) - 1 ).
    ENDIF.
    IF lv_body IS INITIAL.
      RETURN.
    ENDIF.

    DATA lv_encoding TYPE string.
    DATA lv_type TYPE string.
    FIND REGEX 'content-transfer-encoding:\s*([a-z0-9-]+)' IN lv_headers SUBMATCHES lv_encoding.
    FIND REGEX 'content-type:\s*([^;\s]+)' IN lv_headers SUBMATCHES lv_type.

    CASE lv_encoding.
      WHEN 'base64'.
        REPLACE ALL OCCURRENCES OF REGEX '\s' IN lv_body WITH ''.
        TRY.
            content = cl_http_utility=>decode_x_base64( lv_body ).
          CATCH cx_root.
            RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Invalid MIME transfer encoding; version was not exported.`.
        ENDTRY.
      WHEN '' OR '7bit' OR '8bit' OR 'binary'.
        content = from_latin1( lv_body ).
      WHEN OTHERS.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = |Unsupported MIME transfer encoding { lv_encoding }.|.
    ENDCASE.

    IF is_xml( content ) = abap_false AND ( lv_type CP '*/xml' OR lv_type CP '*+xml' ).
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `A MIME XML part is malformed; version was not exported.`.
    ENDIF.
  ENDMETHOD.

  METHOD is_xml.
    " Identity transformation parses the document; the output is discarded
    DATA lv_out TYPE xstring.
    TRY.
        CALL TRANSFORMATION id SOURCE XML content RESULT XML lv_out.
        result = abap_true.
      CATCH cx_root.
        result = abap_false.
    ENDTRY.
  ENDMETHOD.

  METHOD is_xi_control.
    TRY.
        DATA(lo_root) = lcl_xml=>parse( content )->get_root_element( ).

        result = xsdbool( lo_root IS BOUND
                      AND lo_root->get_name( ) = 'Envelope'
                      AND lo_root->get_namespace_uri( ) = lcl_xml=>c_soap
                      AND lo_root->find_from_name_ns( name = 'Manifest' uri = lcl_xml=>c_xi ) IS BOUND ).
      CATCH lcx_po.
        result = abap_false.
    ENDTRY.
  ENDMETHOD.

  METHOD to_latin1.
    cl_abap_conv_in_ce=>create( encoding = '1100' ignore_cerr = abap_true )->convert(
      EXPORTING input = raw
      IMPORTING data  = text ).
  ENDMETHOD.

  METHOD from_latin1.
    cl_abap_conv_out_ce=>create( encoding = '1100' ignore_cerr = abap_true )->convert(
      EXPORTING data   = text
      IMPORTING buffer = raw ).
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* PO gateway: SOAP over SM59 destination POQ_DOWNLOAD
*----------------------------------------------------------------------*
CLASS lcl_po_client DEFINITION FINAL.
  PUBLIC SECTION.
    INTERFACES lif_po_gateway.
  PRIVATE SECTION.
    METHODS call
      IMPORTING iv_operation  TYPE string
                iv_body       TYPE string
      RETURNING VALUE(result) TYPE REF TO if_ixml_element
      RAISING   lcx_po.
ENDCLASS.

CLASS lcl_po_client IMPLEMENTATION.
  METHOD call.
    DATA lo_http TYPE REF TO if_http_client.
    DATA lv_code TYPE i.
    DATA lv_error TYPE string.

    cl_http_client=>create_by_destination(
      EXPORTING destination = gc_destination
      IMPORTING client      = lo_http
      EXCEPTIONS OTHERS     = 1 ).
    IF sy-subrc <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |Cannot create HTTP client for destination { gc_destination } (check SM59).|.
    ENDIF.

    cl_http_utility=>set_request_uri( request = lo_http->request uri = gc_path ).
    lo_http->request->set_method( if_http_request=>co_request_method_post ).
    lo_http->request->set_header_field( name = 'Content-Type' value = 'text/xml' ).
    lo_http->request->set_header_field( name = 'Accept-Charset' value = 'utf-8' ).
    lo_http->request->set_header_field( name = 'SOAPAction' value = '""' ).
    IF iv_operation EQ 'getIntegrationFlows'.
      DATA(lv_envelope) =
        |<soap:Envelope xmlns:soap="{ lcl_xml=>c_soap }" xmlns:m="{ lcl_xml=>c_op }">| &&
        |<soap:Body><m:{ iv_operation }>{ iv_body }</m:{ iv_operation }></soap:Body></soap:Envelope>|.
    ELSEIF iv_operation EQ 'getMessageList'.
      lv_envelope =
      |<soapenv:Envelope xmlns:soapenv="{ lcl_xml=>c_soap }" xmlns:vi="{ lcl_xml=>c_op }" xmlns:ws="{ lcl_xml=>c_data }" xmlns:jl="{ lcl_xml=>c_java }">| &&
      |<soapenv:Body><vi:{ iv_operation }>{ iv_body }</vi:{ iv_operation }></soapenv:Body></soapenv:Envelope>|.
    ELSEIF iv_operation EQ 'getLoggedMessageBytes'.
      lv_envelope =
      |<soapenv:Envelope xmlns:soapenv="{ lcl_xml=>c_soap }" xmlns:vi="{ lcl_xml=>c_op }">| &&
      |<soapenv:Body><vi:{ iv_operation }>{ iv_body }</vi:{ iv_operation }></soapenv:Body></soapenv:Envelope>|.
    ENDIF.



    lo_http->request->set_data( cl_abap_codepage=>convert_to( lv_envelope ) ).
    lo_http->send( EXCEPTIONS OTHERS = 1 ).
    IF sy-subrc = 0.
      lo_http->receive( EXCEPTIONS OTHERS = 1 ).
    ENDIF.
    IF sy-subrc <> 0.
      lo_http->get_last_error( IMPORTING message = lv_error ).
      lo_http->close( EXCEPTIONS OTHERS = 0 ).
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |{ iv_operation }: connection error: { lv_error }|.
    ENDIF.

    lo_http->response->get_status( IMPORTING code = lv_code ).
    DATA(lv_response) = lo_http->response->get_data( ).
    lo_http->close( EXCEPTIONS OTHERS = 0 ).

    IF lv_code = 401 OR lv_code = 403.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |HTTP { lv_code }: check the credentials of destination { gc_destination } and the SOAP/payload-display permissions.|.
    ENDIF.

    DATA(lo_doc) = lcl_xml=>parse( lv_response ).
    DATA(lo_fault) = lo_doc->find_from_name_ns( name = 'Fault' uri = lcl_xml=>c_soap ).
    IF lo_fault IS BOUND.
      DATA(lo_text) = lo_fault->find_from_name( name = 'faultstring' ).
      DATA(lv_fault) = COND string( WHEN lo_text IS BOUND THEN lo_text->get_value( ) ).
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |{ iv_operation }: SOAP fault: { lv_fault }|.
    ENDIF.
    IF lv_code <> 200.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |{ iv_operation }: HTTP { lv_code }.|.
    ENDIF.

    result = lo_doc->find_from_name_ns( name = 'Response' uri = lcl_xml=>c_op ).
    IF result IS NOT BOUND.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |{ iv_operation }: empty or unexpected SOAP response.|.
    ENDIF.
    DATA(lv_nil) = result->get_attribute_ns( name = 'nil' uri = lcl_xml=>c_xsi ).
    IF lv_nil = 'true' OR lv_nil = '1'.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |{ iv_operation }: empty or unexpected SOAP response.|.
    ENDIF.
  ENDMETHOD.

  METHOD lif_po_gateway~get_flows.
    DATA(lo_result) = call( iv_operation = `getIntegrationFlows`
                            iv_body      = `<m:language>en</m:language>` ).
    DATA(lo_flows) = lo_result->get_elements_by_tag_name_ns( name = 'IntegrationFlow' uri = lcl_xml=>c_data ).
    DATA(lo_iterator) = lo_flows->create_iterator( ).
    DATA(lo_node) = lo_iterator->get_next( ).
    WHILE lo_node IS BOUND.
      DATA(lo_flow) = CAST if_ixml_element( lo_node ).
      APPEND VALUE #( name = lcl_xml=>child_text( parent = lo_flow name = 'name' )
                      id   = condense( lcl_xml=>child_text( parent = lo_flow name = 'id' ) ) ) TO flows.
      lo_node = lo_iterator->get_next( ).
    ENDWHILE.
  ENDMETHOD.

  METHOD lif_po_gateway~get_messages.
    " AdapterFilter is an ordered XSD sequence including required scalars
    DATA(lv_body) =
      |<vi:filter>| &&
      |<ws:archive>false</ws:archive><ws:dateType>0</ws:dateType>| &&
      |<ws:fromTime>{ iv_from }</ws:fromTime>| &&
      |<ws:nodeId>0</ws:nodeId><ws:onlyFaultyMessages>false</ws:onlyFaultyMessages>| &&
      |<ws:retries>0</ws:retries><ws:retryInterval>0</ws:retryInterval><ws:timesFailed>0</ws:timesFailed>| &&
      |<ws:toTime>{ iv_to }</ws:toTime><ws:wasEdited>false</ws:wasEdited>| &&
      |<ws:scenarioIDs><jl:String>{ lcl_xml=>xml_escape( iv_ico_id ) }</jl:String></ws:scenarioIDs>| &&
      |<ws:returnLogLocations>true</ws:returnLogLocations>| &&
      |<ws:onlyLogLocationsWithPayload>true</ws:onlyLogLocationsWithPayload>| &&
      |</vi:filter><vi:maxMessages>{ iv_max }</vi:maxMessages>|.
    DATA(lo_result) = call( iv_operation = `getMessageList` iv_body = lv_body ).

    LOOP AT VALUE string_table( ( `warning` ) ( `displayPermissionWarning` ) ) INTO DATA(lv_flag).
      DATA(lv_value) = lcl_xml=>child_text( parent = lo_result name = lv_flag ).
      IF lv_value = 'true' OR lv_value = '1'.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = |PO returned { lv_flag }; results may be incomplete. Check permissions and narrow the time range.|.
      ENDIF.
    ENDLOOP.

    DATA(lo_list) = lcl_xml=>child( parent = lo_result name = 'list' ).
    DATA lo_nodes TYPE REF TO if_ixml_node_collection.
    DATA lv_count TYPE i.
    IF lo_list IS BOUND.
      lo_nodes = lo_list->get_elements_by_tag_name_ns( name = 'AdapterFrameworkData' uri = lcl_xml=>c_data ).
      lv_count = lo_nodes->get_length( ).
    ENDIF.

    IF lcl_xml=>child( parent = lo_result name = 'number' ) IS NOT BOUND.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Search response has no result count.`.
    ENDIF.
    DATA lv_number TYPE i.
    DATA(lv_number_text) = condense( lcl_xml=>child_text( parent = lo_result name = 'number' ) ).
    TRY.
        lv_number = lv_number_text.
      CATCH cx_sy_conversion_error.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Search response has an invalid result count.`.
    ENDTRY.

    IF lv_number >= iv_max OR lv_count >= iv_max.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |Search reached the { iv_max }-message limit. Narrow the time range or increase the limit; nothing has been downloaded.|.
    ENDIF.
    IF lv_number <> lv_count.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Search count differs from returned messages; export would be incomplete.`.
    ENDIF.
    IF lv_count = 0.
      RETURN.
    ENDIF.

    DATA(lo_iterator) = lo_nodes->create_iterator( ).
    DATA(lo_node) = lo_iterator->get_next( ).
    WHILE lo_node IS BOUND.
      DATA(lo_msg) = CAST if_ixml_element( lo_node ).
      DATA(ls_message) = VALUE ty_message(
        key          = condense( lcl_xml=>child_text( parent = lo_msg name = 'messageKey' ) )
        reference_id = condense( lcl_xml=>child_text( parent = lo_msg name = 'referenceID' ) )
        message_id   = condense( lcl_xml=>child_text( parent = lo_msg name = 'messageID' ) )
        start_time   = condense( lcl_xml=>child_text( parent = lo_msg name = 'startTime' ) ) ).

      " first non-empty log location only
      DATA(lo_locations) = lcl_xml=>child( parent = lo_msg name = 'logLocations' ).
      IF lo_locations IS BOUND.
        DATA(lo_strings) = lo_locations->get_elements_by_tag_name_ns( name = 'String' uri = lcl_xml=>c_java ).
        DATA(lo_string_it) = lo_strings->create_iterator( ).
        DATA(lo_string) = lo_string_it->get_next( ).
        WHILE lo_string IS BOUND AND ls_message-version IS INITIAL.
          ls_message-version = condense( lo_string->get_value( ) ).
          lo_string = lo_string_it->get_next( ).
        ENDWHILE.
      ENDIF.
      APPEND ls_message TO messages.
      lo_node = lo_iterator->get_next( ).
    ENDWHILE.
  ENDMETHOD.

  METHOD lif_po_gateway~get_payload.
    DATA(lv_body) =
      |<vi:messageKey>{ lcl_xml=>xml_escape( iv_key ) }</vi:messageKey>| &&
      |<vi:version>{ lcl_xml=>xml_escape( iv_version ) }</vi:version>| &&
      |<vi:archive>false</vi:archive>|.
    DATA(lo_result) = call( iv_operation = `getLoggedMessageBytes` iv_body = lv_body ).
    DATA(lv_base64) = lo_result->get_value( ).
    REPLACE ALL OCCURRENCES OF REGEX '\s' IN lv_base64 WITH ''.
    TRY.
        payload = cl_http_utility=>decode_x_base64( lv_base64 ).
      CATCH cx_root.
        RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Payload response contains invalid base64.`.
    ENDTRY.
    IF payload IS INITIAL.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `PO returned an empty payload.`.
    ENDIF.
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* Frontend (user's PC) file sink
*----------------------------------------------------------------------*
CLASS lcl_frontend_sink DEFINITION FINAL.
  PUBLIC SECTION.
    INTERFACES lif_file_sink.
    METHODS constructor IMPORTING iv_directory TYPE string.
  PRIVATE SECTION.
    DATA mv_directory TYPE string.
    METHODS path
      IMPORTING file_name   TYPE string
      RETURNING VALUE(full) TYPE string.
ENDCLASS.

CLASS lcl_frontend_sink IMPLEMENTATION.
  METHOD constructor.
    mv_directory = iv_directory.
  ENDMETHOD.

  METHOD path.
    IF mv_directory CP '*\'.
      full = mv_directory && file_name.
    ELSE.
      full = mv_directory && '\' && file_name.
    ENDIF.
  ENDMETHOD.

  METHOD lif_file_sink~exists.
    DATA lv_exists TYPE abap_bool.
    cl_gui_frontend_services=>file_exist(
      EXPORTING file   = path( file_name )
      RECEIVING result = lv_exists
      EXCEPTIONS OTHERS = 1 ).
    IF sy-subrc <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `Cannot check the output folder (is SAP GUI available?).`.
    ENDIF.
    result = lv_exists.
  ENDMETHOD.

  METHOD lif_file_sink~save.
    DATA(lt_data) = cl_bcs_convert=>xstring_to_solix( content ).
    cl_gui_frontend_services=>gui_download(
      EXPORTING bin_filesize = xstrlen( content )
                filename     = path( file_name )
                filetype     = 'BIN'
      CHANGING  data_tab     = lt_data
      EXCEPTIONS OTHERS      = 1 ).
    IF sy-subrc <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = |Could not write file { file_name }.|.
    ENDIF.
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* Search orchestration
*----------------------------------------------------------------------*
CLASS lcl_search_service DEFINITION FINAL.
  PUBLIC SECTION.
    METHODS constructor
      IMPORTING io_gateway  TYPE REF TO lif_po_gateway
                io_sink     TYPE REF TO lif_file_sink
                iv_progress TYPE abap_bool DEFAULT abap_false.
    METHODS run
      IMPORTING iv_ico_name TYPE string
                iv_ico_id   TYPE string
                iv_from     TYPE string
                iv_to       TYPE string
                iv_text     TYPE string
                iv_max      TYPE i
      EXPORTING et_results  TYPE ty_results
                es_summary  TYPE ty_summary
      RAISING   lcx_po.
    CLASS-METHODS text_matches
      IMPORTING content       TYPE xstring
                needle        TYPE string
      RETURNING VALUE(result) TYPE abap_bool.
  PRIVATE SECTION.
    DATA mo_gateway  TYPE REF TO lif_po_gateway.
    DATA mo_sink     TYPE REF TO lif_file_sink.
    DATA mv_progress TYPE abap_bool.
ENDCLASS.

CLASS lcl_search_service IMPLEMENTATION.
  METHOD constructor.
    mo_gateway = io_gateway.
    mo_sink = io_sink.
    mv_progress = iv_progress.
  ENDMETHOD.

  METHOD text_matches.
    IF needle IS INITIAL.
      result = abap_true.
      RETURN.
    ENDIF.
    " Case-insensitive literal search on the UTF-8 decoded payload
    DATA lv_text TYPE string.
    cl_abap_conv_in_ce=>create( encoding = 'UTF-8' ignore_cerr = abap_true replacement = '?' )->convert(
      EXPORTING input = content
      IMPORTING data  = lv_text ).
    result = xsdbool( find( val = lv_text sub = needle case = abap_false ) <> -1 ).
  ENDMETHOD.

  METHOD run.
    CLEAR: et_results, es_summary.
    " Raises (and downloads nothing) if the result reaches the cap
    DATA(lt_messages) = mo_gateway->get_messages( iv_ico_id = iv_ico_id
                                                  iv_from   = iv_from
                                                  iv_to     = iv_to
                                                  iv_max    = iv_max ).
    es_summary-candidates = lines( lt_messages ).
    DATA(lv_scenario) = lcl_file_namer=>sanitize( iv_ico_name ).

    LOOP AT lt_messages ASSIGNING FIELD-SYMBOL(<ls_message>).
      DATA(lv_index) = sy-tabix.
      IF mv_progress = abap_true.
        CALL FUNCTION 'SAPGUI_PROGRESS_INDICATOR'
          EXPORTING
            percentage = lv_index * 100 / es_summary-candidates
            text       = |Checking message { lv_index } of { es_summary-candidates }...|.
      ENDIF.

      DATA(ls_row) = VALUE ty_result( message_key  = <ls_message>-key
                                      reference_id = <ls_message>-reference_id
                                      message_id   = <ls_message>-message_id
                                      start_time   = <ls_message>-start_time ).
      DATA lv_matched TYPE abap_bool.
      lv_matched = abap_false.
      TRY.
          IF <ls_message>-key IS INITIAL OR <ls_message>-version IS INITIAL.
            "RAISE EXCEPTION TYPE lcx_po( `No message key or logged payload location.` ).
          ENDIF.
          DATA(lt_parts) = lcl_payload_parser=>parse(
            mo_gateway->get_payload( iv_key = <ls_message>-key iv_version = <ls_message>-version ) ).
          DATA(lv_stem) = lcl_file_namer=>message_stem( is_message  = <ls_message>
                                                        iv_scenario = lv_scenario ).
          LOOP AT lt_parts INTO DATA(lv_part).
            IF text_matches( content = lv_part needle = iv_text ) = abap_false.
              CONTINUE.
            ENDIF.
            lv_matched = abap_true.
            DATA(lv_name) = lcl_file_namer=>unique_name( iv_stem = lv_stem io_sink = mo_sink ).
            mo_sink->save( file_name = lv_name content = lv_part ).
            ls_row-file_name = lv_name.
            ls_row-status = `Saved`.
            APPEND ls_row TO et_results.
            es_summary-saved = es_summary-saved + 1.
          ENDLOOP.
          IF lv_matched = abap_true.
            es_summary-matched = es_summary-matched + 1.
          ENDIF.
        CATCH lcx_po INTO DATA(lx_po).
          ls_row-status = `Error`.
          ls_row-error = lx_po->get_text( ).
          APPEND ls_row TO et_results.
          es_summary-errors = es_summary-errors + 1.
        CATCH cx_root INTO DATA(lx_root).
          ls_row-status = `Error`.
          ls_row-error = lx_root->get_text( ).
          APPEND ls_row TO et_results.
          es_summary-errors = es_summary-errors + 1.
      ENDTRY.
    ENDLOOP.
  ENDMETHOD.
ENDCLASS.

*----------------------------------------------------------------------*
* Report UI
*----------------------------------------------------------------------*
CLASS lcl_report DEFINITION FINAL.
  PUBLIC SECTION.
    CLASS-METHODS init_texts.
    CLASS-METHODS f4_ico.
    CLASS-METHODS f4_dir.
    CLASS-METHODS execute.
  PRIVATE SECTION.
    CLASS-DATA gt_flows TYPE ty_flows.
    CLASS-DATA gv_flows_loaded TYPE abap_bool.
    CLASS-METHODS flows
      RETURNING VALUE(result) TYPE ty_flows
      RAISING   lcx_po.
    CLASS-METHODS to_iso
      IMPORTING iv_date      TYPE d
                iv_time      TYPE t
      EXPORTING ev_iso       TYPE string
                ev_timestamp TYPE timestamp.
    CLASS-METHODS show
      IMPORTING it_results TYPE ty_results.
ENDCLASS.

CLASS lcl_report IMPLEMENTATION.
  METHOD init_texts.
    t_b1 = 'Search'.
    t_b2 = 'Notes'.
    c_ico = 'ICO name'.
    c_from = 'From (date / time)'.
    c_to = 'To (date / time)'.
    c_text = 'Search text (optional)'.
    c_max = 'Max messages'.
    c_dir = 'Output folder (PC)'.
    c_h1 = 'Only the FIRST logged version of each message is searched.'.
    c_h2 = 'Text only present in later versions will NOT be found.'.
    c_h3 = 'Blank text saves all messages; at the max limit nothing is downloaded.'.
  ENDMETHOD.

  METHOD flows.
    IF gv_flows_loaded = abap_false.
      DATA(lo_client) = NEW lcl_po_client( ).
      gt_flows = lo_client->lif_po_gateway~get_flows( ).
      gv_flows_loaded = abap_true.
    ENDIF.
    result = gt_flows.
  ENDMETHOD.

  METHOD f4_ico.
    TYPES: BEGIN OF ty_f4,
             id   TYPE zrh_pa_ed_ico_id,
             name TYPE zrh_pa_ed_ico_name,
           END OF ty_f4.
    DATA lt_f4 TYPE STANDARD TABLE OF ty_f4 WITH DEFAULT KEY.

    TRY.
        DATA(lt_flows) = flows( ).
      CATCH lcx_po INTO DATA(lx_po).
        MESSAGE lx_po->get_text( ) TYPE 'S' DISPLAY LIKE 'E'.
        RETURN.
    ENDTRY.
    lt_f4 = VALUE #( FOR ls_flow IN lt_flows ( id   = ls_flow-id
                                               name = ls_flow-name ) ).
    SORT lt_f4 BY name.
    DELETE ADJACENT DUPLICATES FROM lt_f4 COMPARING name.

    CALL FUNCTION 'F4IF_INT_TABLE_VALUE_REQUEST'
      EXPORTING
        retfield    = 'NAME'
        dynpprog    = sy-repid
        dynpnr      = sy-dynnr
        dynprofield = 'P_ICO'
        value_org   = 'S'
      TABLES
        value_tab   = lt_f4
      EXCEPTIONS
        OTHERS      = 1.
  ENDMETHOD.

  METHOD f4_dir.
    DATA lv_folder TYPE string.
    cl_gui_frontend_services=>directory_browse(
      CHANGING selected_folder = lv_folder
      EXCEPTIONS OTHERS        = 1 ).
    IF sy-subrc = 0 AND lv_folder IS NOT INITIAL.
      p_dir = lv_folder.
    ENDIF.
  ENDMETHOD.

  METHOD to_iso.
    " Local time of the user converted to UTC, sent with an explicit offset
    CONVERT DATE iv_date TIME iv_time INTO TIME STAMP ev_timestamp TIME ZONE sy-zonlo.
    ev_iso = |{ ev_timestamp TIMESTAMP = ISO }Z|.
  ENDMETHOD.

  METHOD execute.
    DATA lv_from TYPE string.
    DATA lv_to TYPE string.
    DATA lv_ts_from TYPE timestamp.
    DATA lv_ts_to TYPE timestamp.
    DATA lt_results TYPE ty_results.
    DATA ls_summary TYPE ty_summary.
    DATA lt_ids TYPE string_table.

    to_iso( EXPORTING iv_date = p_dfrom iv_time = p_tfrom IMPORTING ev_iso = lv_from ev_timestamp = lv_ts_from ).
    to_iso( EXPORTING iv_date = p_dto iv_time = p_tto IMPORTING ev_iso = lv_to ev_timestamp = lv_ts_to ).
    IF lv_ts_to <= lv_ts_from.
      MESSAGE 'The end date/time must be later than the start date/time.' TYPE 'S' DISPLAY LIKE 'E'.
      RETURN.
    ENDIF.
    IF p_max < 1.
      MESSAGE 'Max messages must be positive.' TYPE 'S' DISPLAY LIKE 'E'.
      RETURN.
    ENDIF.

    TRY.
        DATA(lv_name) = condense( p_ico ).
        DATA(lt_flows) = flows( ).
        LOOP AT lt_flows INTO DATA(ls_flow) WHERE name = lv_name.
          IF NOT line_exists( lt_ids[ table_line = ls_flow-id ] ).
            APPEND ls_flow-id TO lt_ids.
          ENDIF.
        ENDLOOP.
        IF lt_ids IS INITIAL.
          RAISE EXCEPTION TYPE lcx_po EXPORTING text = |No integration flow named { lv_name }. Use the search help to pick an ICO.|.
        ELSEIF lines( lt_ids ) > 1.
          RAISE EXCEPTION TYPE lcx_po EXPORTING text = |Integration flow name { lv_name } is ambiguous in SAP PO.|.
        ENDIF.

        DATA(lo_service) = NEW lcl_search_service(
          io_gateway  = NEW lcl_po_client( )
          io_sink     = NEW lcl_frontend_sink( p_dir )
          iv_progress = abap_true ).
        lo_service->run(
          EXPORTING iv_ico_name = lv_name
                    iv_ico_id   = lt_ids[ 1 ]
                    iv_from     = lv_from
                    iv_to       = lv_to
                    iv_text     = p_text
                    iv_max      = p_max
          IMPORTING et_results  = lt_results
                    es_summary  = ls_summary ).
      CATCH lcx_po INTO DATA(lx_po).
        MESSAGE lx_po->get_text( ) TYPE 'S' DISPLAY LIKE 'E'.
        RETURN.
    ENDTRY.

    MESSAGE |{ ls_summary-candidates } candidate(s), { ls_summary-matched } matched, | &&
            |{ ls_summary-saved } file(s) saved, { ls_summary-errors } error(s).|
            TYPE 'S'.
    IF lt_results IS NOT INITIAL.
      show( lt_results ).
    ENDIF.
  ENDMETHOD.

  METHOD show.
    DATA lt_table TYPE ty_results.
    lt_table = it_results.
    TRY.
        cl_salv_table=>factory( IMPORTING r_salv_table = DATA(lo_alv)
                                CHANGING  t_table      = lt_table ).
        lo_alv->get_columns( )->set_optimize( abap_true ).
        lo_alv->get_columns( )->get_column( 'MESSAGE_KEY' )->set_medium_text( 'Message Key' ).
        lo_alv->get_columns( )->get_column( 'REFERENCE_ID' )->set_medium_text( 'Reference Id' ).
        lo_alv->get_columns( )->get_column( 'MESSAGE_ID' )->set_medium_text( 'Message Id' ).
        lo_alv->get_columns( )->get_column( 'START_TIME' )->set_medium_text( 'Start Time' ).
        lo_alv->get_columns( )->get_column( 'FILE_NAME' )->set_medium_text( 'File Name' ).
        lo_alv->get_columns( )->get_column( 'STATUS' )->set_medium_text( 'Status' ).
        lo_alv->get_functions( )->set_all( abap_true ).
        lo_alv->display( ).
      CATCH: cx_salv_msg, cx_salv_not_found.
        MESSAGE 'The result list could not be displayed.' TYPE 'S' DISPLAY LIKE 'E'.
    ENDTRY.
  ENDMETHOD.
ENDCLASS.

INITIALIZATION.
  lcl_report=>init_texts( ).

AT SELECTION-SCREEN ON VALUE-REQUEST FOR p_ico.
  lcl_report=>f4_ico( ).

AT SELECTION-SCREEN ON VALUE-REQUEST FOR p_dir.
  lcl_report=>f4_dir( ).

START-OF-SELECTION.
  lcl_report=>execute( ).

*----------------------------------------------------------------------*
* ABAP Unit tests
*----------------------------------------------------------------------*
CLASS ltd_sink DEFINITION FINAL FOR TESTING.
  PUBLIC SECTION.
    INTERFACES lif_file_sink.
    DATA mt_names TYPE string_table.
ENDCLASS.

CLASS ltd_sink IMPLEMENTATION.
  METHOD lif_file_sink~exists.
    result = xsdbool( line_exists( mt_names[ table_line = file_name ] ) ).
  ENDMETHOD.
  METHOD lif_file_sink~save.
    APPEND file_name TO mt_names.
  ENDMETHOD.
ENDCLASS.

CLASS ltd_gateway DEFINITION FINAL FOR TESTING.
  PUBLIC SECTION.
    INTERFACES lif_po_gateway.
    TYPES: BEGIN OF ty_payload,
             key     TYPE string,
             content TYPE xstring,
           END OF ty_payload.
    DATA mt_messages TYPE ty_messages.
    DATA mt_payloads TYPE HASHED TABLE OF ty_payload WITH UNIQUE KEY key.
ENDCLASS.

CLASS ltd_gateway IMPLEMENTATION.
  METHOD lif_po_gateway~get_flows.
  ENDMETHOD.
  METHOD lif_po_gateway~get_messages.
    messages = mt_messages.
  ENDMETHOD.
  METHOD lif_po_gateway~get_payload.
    ASSIGN mt_payloads[ key = iv_key ] TO FIELD-SYMBOL(<ls_payload>).
    IF sy-subrc <> 0.
      RAISE EXCEPTION TYPE lcx_po EXPORTING text = `simulated failure`.
    ENDIF.
    payload = <ls_payload>-content.
  ENDMETHOD.
ENDCLASS.

CLASS ltc_namer DEFINITION FINAL FOR TESTING RISK LEVEL HARMLESS DURATION SHORT.
  PRIVATE SECTION.
    METHODS sanitize FOR TESTING.
    METHODS stem FOR TESTING.
    METHODS collision FOR TESTING RAISING lcx_po.
ENDCLASS.

CLASS ltc_namer IMPLEMENTATION.
  METHOD sanitize.
    cl_abap_unit_assert=>assert_equals( act = lcl_file_namer=>sanitize( `a/b:c*d` ) exp = `a_b_c_d` ).
    cl_abap_unit_assert=>assert_equals( act = lcl_file_namer=>sanitize( `CON` ) exp = `_CON` ).
    cl_abap_unit_assert=>assert_equals( act = lcl_file_namer=>sanitize( ` .. ` ) exp = `scenario` ).
    cl_abap_unit_assert=>assert_equals( act = strlen( lcl_file_namer=>sanitize( repeat( val = `x` occ = 200 ) ) )
                                        exp = 120 ).
  ENDMETHOD.

  METHOD stem.
    DATA(ls_msg) = VALUE ty_message( key = `K` reference_id = `R1/x` message_id = `M`
                                     start_time = `2026-11-17T09:05:07.123+01:00` ).
    cl_abap_unit_assert=>assert_equals(
      act = lcl_file_namer=>message_stem( is_message = ls_msg iv_scenario = `ICO` )
      exp = `MsgR1_x_ICO_20261117_090507` ).
    ls_msg-reference_id = ``.
    ls_msg-start_time = `bad`.
    cl_abap_unit_assert=>assert_equals(
      act = lcl_file_namer=>message_stem( is_message = ls_msg iv_scenario = `ICO` )
      exp = `MsgM_ICO_unknown-start` ).
    ls_msg-message_id = ``.
    cl_abap_unit_assert=>assert_equals(
      act = lcl_file_namer=>message_stem( is_message = ls_msg iv_scenario = `ICO` )
      exp = `MsgK_ICO_unknown-start` ).
  ENDMETHOD.

  METHOD collision.
    DATA(lo_sink) = NEW ltd_sink( ).
    lo_sink->mt_names = VALUE #( ( `S.xml` ) ( `S_2.xml` ) ).
    cl_abap_unit_assert=>assert_equals(
      act = lcl_file_namer=>unique_name( iv_stem = `S` io_sink = lo_sink )
      exp = `S_3.xml` ).
  ENDMETHOD.
ENDCLASS.

CLASS ltc_parser DEFINITION FINAL FOR TESTING RISK LEVEL HARMLESS DURATION SHORT.
  PRIVATE SECTION.
    METHODS plain_xml FOR TESTING RAISING lcx_po.
    METHODS xi_control_only FOR TESTING.
    METHODS mime_skips_non_xml FOR TESTING RAISING lcx_po.
    METHODS not_xml_nor_mime FOR TESTING.
    CLASS-METHODS x IMPORTING s TYPE string RETURNING VALUE(r) TYPE xstring.
ENDCLASS.

CLASS ltc_parser IMPLEMENTATION.
  METHOD x.
    r = cl_abap_codepage=>convert_to( s ).
  ENDMETHOD.

  METHOD plain_xml.
    DATA(lt_parts) = lcl_payload_parser=>parse( x( `<a>1</a>` ) ).
    cl_abap_unit_assert=>assert_equals( act = lines( lt_parts ) exp = 1 ).
  ENDMETHOD.

  METHOD xi_control_only.
    DATA(lv_xml) = |<s:Envelope xmlns:s="{ lcl_xml=>c_soap }"><s:Header>| &&
                   |<sap:Manifest xmlns:sap="{ lcl_xml=>c_xi }"/>| &&
                   |</s:Header></s:Envelope>|.
    TRY.
        lcl_payload_parser=>parse( x( lv_xml ) ).
        cl_abap_unit_assert=>fail( ).
      CATCH lcx_po.
    ENDTRY.
  ENDMETHOD.

  METHOD mime_skips_non_xml.
    DATA(lv_mime) = |--B1\r\nContent-Type: text/xml\r\n\r\n<a>1</a>\r\n--B1\r\n| &&
                    |Content-Type: text/plain\r\n\r\nhello\r\n--B1--\r\n|.
    DATA(lt_parts) = lcl_payload_parser=>parse( x( lv_mime ) ).
    cl_abap_unit_assert=>assert_equals( act = lines( lt_parts ) exp = 1 ).
    cl_abap_unit_assert=>assert_equals( act = lt_parts[ 1 ] exp = x( `<a>1</a>` ) ).
  ENDMETHOD.

  METHOD not_xml_nor_mime.
    TRY.
        lcl_payload_parser=>parse( x( `plain text` ) ).
        cl_abap_unit_assert=>fail( ).
      CATCH lcx_po.
    ENDTRY.
  ENDMETHOD.
ENDCLASS.

CLASS ltc_service DEFINITION FINAL FOR TESTING RISK LEVEL HARMLESS DURATION SHORT.
  PRIVATE SECTION.
    DATA mo_gateway TYPE REF TO ltd_gateway.
    DATA mo_sink TYPE REF TO ltd_sink.
    METHODS setup.
    METHODS run
      IMPORTING iv_text    TYPE string
      EXPORTING es_summary TYPE ty_summary
      RAISING   lcx_po.
    METHODS only_matches_are_saved FOR TESTING RAISING lcx_po.
    METHODS blank_text_saves_all_and_err FOR TESTING RAISING lcx_po.
ENDCLASS.

CLASS ltc_service IMPLEMENTATION.
  METHOD setup.
    mo_gateway = NEW #( ).
    mo_sink = NEW #( ).
    DATA(lv_time) = `2026-11-17T09:05:07Z`.
    mo_gateway->mt_messages = VALUE #(
      ( key = `a` reference_id = `RA` start_time = lv_time version = `v1` )
      ( key = `b` reference_id = `RB` start_time = lv_time version = `v1` )
      ( key = `c` reference_id = `RC` start_time = lv_time version = `v1` ) ).
    mo_gateway->mt_payloads = VALUE #(
      ( key = `a` content = cl_abap_codepage=>convert_to( `<x>Hello World</x>` ) )
      ( key = `b` content = cl_abap_codepage=>convert_to( `<x>other</x>` ) ) ).
    " message c has no payload: the fake gateway raises for it
  ENDMETHOD.

  METHOD run.
    DATA lt_results TYPE ty_results.
    NEW lcl_search_service( io_gateway = mo_gateway io_sink = mo_sink )->run(
      EXPORTING iv_ico_name = `ICO` iv_ico_id = `id` iv_from = `f` iv_to = `t`
                iv_text = iv_text iv_max = 100
      IMPORTING et_results = lt_results es_summary = es_summary ).
  ENDMETHOD.

  METHOD only_matches_are_saved.
    run( EXPORTING iv_text = `hello world` IMPORTING es_summary = DATA(ls_summary) ).
    cl_abap_unit_assert=>assert_equals( act = ls_summary-matched exp = 1 ).
    cl_abap_unit_assert=>assert_equals( act = ls_summary-errors exp = 1 ).
    cl_abap_unit_assert=>assert_equals( act = mo_sink->mt_names
                                        exp = VALUE string_table( ( `MsgRA_ICO_20261117_090507.xml` ) ) ).
  ENDMETHOD.

  METHOD blank_text_saves_all_and_err.
    run( EXPORTING iv_text = `` IMPORTING es_summary = DATA(ls_summary) ).
    cl_abap_unit_assert=>assert_equals( act = ls_summary-saved exp = 2 ).
    cl_abap_unit_assert=>assert_equals( act = ls_summary-errors exp = 1 ).
  ENDMETHOD.
ENDCLASS.