#!/usr/bin/env python3
"""Validate acceptance procedures and export blank acceptance checklists."""

import argparse
from pathlib import Path
import re
import sys

from openpyxl import Workbook
from openpyxl.formatting.rule import CellIsRule
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter
from openpyxl.worksheet.pagebreak import Break
from openpyxl.worksheet.datavalidation import DataValidation


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from engdoc_metadata import apply_workbook_metadata, load_and_validate_metadata
from engdoc_org import read_headings, read_keywords


PROCEDURE_ID = re.compile(r"^ATP-[A-Za-z0-9-]+$")
VALID_STATUSES = {"DRAFT", "REVIEW", "APPROVED", "RETIRED"}
STAGE_ORDER = ("FAT", "SAT")


def split_values(value):
    """Split a comma- or whitespace-separated property value."""
    return list(dict.fromkeys(item for item in re.split(r"[\s,]+", value.strip()) if item))


LIST_ITEM = re.compile(r"^(?:[-+]|\d+[.)])\s")


def cell_text(lines):
    """Return Org body LINES as plain cell text.

    Wrapped paragraph lines are joined, paragraphs are separated by a blank
    line, and list items and table rows keep their own lines.  Comments,
    keywords, and drawers are dropped.
    """
    paragraphs = []
    current = []
    for raw in lines:
        line = raw.strip()
        if line.startswith(("#", ":")):
            continue
        if not line:
            if current:
                paragraphs.append(current)
                current = []
        elif LIST_ITEM.match(line) or line.startswith("|") or not current:
            current.append(line)
        else:
            current[-1] += " " + line
    if current:
        paragraphs.append(current)
    return "\n\n".join("\n".join(paragraph) for paragraph in paragraphs)


def procedure_text(headings, index):
    """Return the full procedure text for the heading at INDEX in HEADINGS.

    Subsections (for example Method, Acceptance Criteria, Data to Record)
    are included under their titles, so the execution sheet carries the
    whole procedure.
    """
    heading = headings[index]
    parts = [cell_text(heading.body)]
    for child in headings[index + 1:]:
        if child.level <= heading.level or child.properties.get("CUSTOM_ID"):
            break
        body = cell_text(child.body)
        parts.append(f"{child.title}:\n{body}" if body else f"{child.title}:")
    return "\n\n".join(part for part in parts if part)


def parse_procedures(path):
    """Return acceptance procedures parsed from Org PATH."""
    procedures = []
    headings = read_headings(path)
    inherited = []  # Tags of the enclosing headings, by level.
    for index, heading in enumerate(headings):
        inherited = inherited[: heading.level - 1]
        inherited += [[]] * (heading.level - 1 - len(inherited))
        tags = [tag for level_tags in inherited for tag in level_tags] + heading.tags
        inherited.append(heading.tags)
        procedure_id = heading.properties.get("CUSTOM_ID", "").strip()
        if not procedure_id.startswith("ATP-"):
            continue
        if "STAGES" in heading.properties:
            raise ValueError(
                f"{procedure_id}: STAGES is no longer a property; tag the "
                "procedure or its section heading with :FAT: and/or :SAT: "
                "instead"
            )
        if not PROCEDURE_ID.fullmatch(procedure_id):
            raise ValueError(f"Invalid acceptance procedure ID: {procedure_id}")
        description = procedure_text(headings, index)
        procedures.append({
            "id": procedure_id,
            "title": heading.title,
            "category": " / ".join(heading.path),
            "section": heading.path[-1] if heading.path else "",
            "description": description,
            "method": heading.properties.get("METHOD", "").strip(),
            "status": heading.properties.get("STATUS", "").strip().upper(),
            "owner": heading.properties.get("OWNER", "").strip(),
            # Org tag inheritance: a section's stage tags apply to its procedures.
            "stages": [stage for stage in STAGE_ORDER
                       if stage in {tag.upper() for tag in tags}],
            "requirements": split_values(heading.properties.get("REQUIREMENTS", "")),
            "design_items": split_values(heading.properties.get("DESIGN_ITEMS", "")),
            "equipment": split_values(heading.properties.get("EQUIPMENT", "")),
            "criteria": heading.properties.get("ACCEPTANCE_CRITERIA", "").strip(),
        })
    seen = set()
    for procedure in procedures:
        if procedure["id"] in seen:
            raise ValueError(f"Duplicate acceptance procedure ID: {procedure['id']}")
        seen.add(procedure["id"])
    return procedures


def validate_procedures(procedures):
    """Validate PROCEDURES and return nonfatal warnings."""
    if not procedures:
        raise ValueError("No acceptance procedures found (expected ATP-* CUSTOM_ID)")
    warnings = []
    for procedure in procedures:
        procedure_id = procedure["id"]
        if procedure["status"] not in VALID_STATUSES:
            raise ValueError(
                f"{procedure_id}: invalid or missing STATUS; expected one of "
                f"{', '.join(sorted(VALID_STATUSES))}"
            )
        if not procedure["owner"]:
            raise ValueError(f"{procedure_id}: missing OWNER")
        if not procedure["stages"]:
            raise ValueError(
                f"{procedure_id}: no stage; tag the procedure or its section "
                "heading with :FAT: and/or :SAT:"
            )
        if not procedure["criteria"]:
            raise ValueError(f"{procedure_id}: missing ACCEPTANCE_CRITERIA")
        if not procedure["requirements"]:
            warnings.append(f"{procedure_id}: no requirement references")
        if not procedure["design_items"]:
            warnings.append(f"{procedure_id}: no design-item references")
        if not procedure["equipment"]:
            warnings.append(f"{procedure_id}: no equipment references")
    return warnings


STAGE_TITLES = {
    "FAT": "Factory Acceptance Test",
    "SAT": "Site Acceptance Test",
}
DEFAULT_IDENTIFICATION = [
    "Machine Serial Number", "Installation Site", "Test Date",
    "Software Revision", "Configuration File", "Test Sample Set",
    "Calibration Status", "Operator(s)",
]
IDENTIFICATION_TABLE = "system-identification"

TITLE_FILL = PatternFill("solid", fgColor="1F4E78")
BANNER_FILL = PatternFill("solid", fgColor="D9EAF7")
HEADER_FILL = PatternFill("solid", fgColor="5B9BD5")
LABEL_FILL = PatternFill("solid", fgColor="E7E6E6")
THIN = Side(style="thin", color="A6A6A6")
BOX = Border(left=THIN, right=THIN, top=THIN, bottom=THIN)
WRAP_TOP = Alignment(wrap_text=True, vertical="top")
COLUMNS = [  # (header, width in characters)
    ("ID", 18), ("Requirement / Check", 38), ("Method", 22),
    ("Acceptance Criteria", 52), ("Result / Evidence", 36), ("Status", 14),
    ("Date", 19),
]
LAST_COLUMN = get_column_letter(len(COLUMNS))


def stage_id(procedure_id, stage):
    """Return the execution record ID for PROCEDURE_ID at STAGE.

    One procedure definition (ATP-SYS-001) is executed as FAT-SYS-001 and/or
    SAT-SYS-001, so each checklist carries its stage's prefix.
    """
    return stage + procedure_id[len("ATP"):]


def read_identification(path):
    """Return (label, value) pairs from the Org table named system-identification.

    The table's first column holds field labels and its second the planned
    values, which may be blank.  Without such a table, a default field list
    with blank values is returned.
    """
    lines = Path(path).read_text(encoding="utf-8").splitlines()
    marker = f"#+name: {IDENTIFICATION_TABLE}"
    for index, line in enumerate(lines):
        if line.strip().lower() != marker:
            continue
        rows = []
        for row in lines[index + 1:]:
            row = row.strip()
            if not row.startswith("|"):
                break
            if row.startswith("|-"):
                rows = []  # Everything above the separator is the header.
                continue
            cells = [cell.strip() for cell in row.strip("|").split("|")]
            value = cells[1] if len(cells) > 1 else ""
            value = re.sub(r"^([=~])(.*)\1$", r"\2", value)
            rows.append((cells[0], value))
        return rows
    return [(label, "") for label in DEFAULT_IDENTIFICATION]


def row_height(cells, minimum=20):
    """Estimate a row height in points that shows wrapped CELLS in full.

    CELLS is a list of (text, column width in characters).
    """
    lines = 1
    for text, width in cells:
        if text:
            lines = max(lines, sum(
                max(1, -(-len(line) // max(1, width - 2)))
                for line in str(text).split("\n")
            ))
    return max(minimum, 15 * lines + 5)


def banner(sheet, row, text, fill=BANNER_FILL, size=11, color=None, height=None):
    """Write a full-width banner row."""
    sheet.merge_cells(f"A{row}:{LAST_COLUMN}{row}")
    cell = sheet.cell(row=row, column=1, value=text)
    cell.font = Font(bold=True, size=size, color=color)
    cell.fill = fill
    cell.alignment = Alignment(vertical="center")
    if height:
        sheet.row_dimensions[row].height = height


def label_value(sheet, row, label_range, value_range, label, value=None,
                height=22):
    """Write a shaded label cell range and an entry cell range on ROW."""
    sheet.merge_cells(label_range) if ":" in label_range else None
    sheet.merge_cells(value_range) if ":" in value_range else None
    label_cell = sheet[label_range.split(":")[0]]
    label_cell.value = label
    label_cell.font = Font(bold=True)
    label_cell.fill = LABEL_FILL
    value_cell = sheet[value_range.split(":")[0]]
    value_cell.value = value or None
    for area in (label_range, value_range):
        for line in sheet[area] if ":" in area else ((sheet[area],),):
            for cell in line:
                cell.border = BOX
                cell.alignment = Alignment(wrap_text=True, vertical="center")
    sheet.row_dimensions[row].height = height


def write_checklist(sheet, stage, procedures, identification, metadata, linked):
    """Write the execution checklist for STAGE onto SHEET."""
    project = metadata["ENGDOC_PROJECT_NAME"]
    stage_title = STAGE_TITLES.get(stage, stage.title())
    sheet.sheet_view.showGridLines = False
    for index, (_, width) in enumerate(COLUMNS, 1):
        sheet.column_dimensions[get_column_letter(index)].width = width

    banner(sheet, 1, f"{project} - {stage_title}".upper(), TITLE_FILL, 16,
           "FFFFFF", 28)
    banner(sheet, 3, "SYSTEM IDENTIFICATION")
    row = 4
    for offset in range(0, len(identification), 2):
        left = identification[offset]
        label_value(sheet, row, f"A{row}", f"B{row}:C{row}", *left)
        if offset + 1 < len(identification):
            label_value(sheet, row, f"D{row}", f"E{row}:{LAST_COLUMN}{row}",
                        *identification[offset + 1])
        row += 1

    row += 1
    banner(sheet, row, "ACCEPTANCE CHECKLIST")
    row += 1
    header_row = row
    for index, (header, _) in enumerate(COLUMNS, 1):
        cell = sheet.cell(row=row, column=index, value=header)
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = HEADER_FILL
        cell.border = BOX
        cell.alignment = Alignment(horizontal="center", vertical="center",
                                   wrap_text=True)
    sheet.row_dimensions[row].height = 30

    first_item = row + 1
    section = None
    status_cells = []
    for procedure in procedures:
        if procedure["section"] != section:
            section = procedure["section"]
            row += 1
            banner(sheet, row, section.upper())
        row += 1
        values = [stage_id(procedure["id"], stage), procedure["title"],
                  procedure["method"], procedure["criteria"], None, None, None]
        for index, value in enumerate(values, 1):
            cell = sheet.cell(row=row, column=index, value=value)
            cell.border = BOX
            cell.alignment = WRAP_TOP
        if procedure["id"] in linked:
            id_cell = sheet.cell(row=row, column=1)
            id_cell.hyperlink = f"#'Procedures'!A{linked[procedure['id']]}"
            id_cell.font = Font(color="0563C1", underline="single")
        sheet.cell(row=row, column=6).alignment = Alignment(
            horizontal="center", vertical="center")
        date = sheet.cell(row=row, column=7)
        date.number_format = "d-mmm-yy"
        date.alignment = Alignment(horizontal="center", vertical="top")
        sheet.row_dimensions[row].height = row_height(
            [(values[1], 38), (values[2], 22), (values[3], 52)])
        status_cells.append(f"F{row}")

    if status_cells:
        status = DataValidation(type="list", formula1='"PASS,FAIL,N/A"',
                                allow_blank=True)
        status.error = "Select PASS, FAIL, or N/A."
        status.showErrorMessage = True
        sheet.add_data_validation(status)
        status.add(f"F{first_item}:F{row}")
        for value, color in (("PASS", "C6EFCE"), ("FAIL", "FFC7CE"),
                             ("N/A", "E7E6E6")):
            sheet.conditional_formatting.add(
                f"F{first_item}:F{row}",
                CellIsRule(operator="equal", formula=[f'"{value}"'],
                           fill=PatternFill("solid", bgColor=color)),
            )

    row += 2
    # Start the sign-off block on a new printed page so it stays together.
    sheet.row_breaks.append(Break(id=row - 1))
    banner(sheet, row, "OVERALL DISPOSITION")
    supplier = metadata.get("ENGDOC_SUPPLIER") or "Supplier"
    customer = metadata.get("ENGDOC_CUSTOMER") or "Customer"
    fields = [
        ("Acceptance Result", 22), ("Open Items Reference", 22),
        ("Comments", 44), (f"{supplier} Representative", 22),
        ("Signature / Date", 22), (f"{customer} Representative", 22),
        ("Signature / Date", 22),
    ]
    for label, height in fields:
        row += 1
        label_value(sheet, row, f"A{row}:B{row}", f"C{row}:{LAST_COLUMN}{row}",
                    label, height=height)
        if label == "Acceptance Result":
            result = DataValidation(
                type="list", formula1='"PASS,PASS WITH OPEN ITEMS,FAIL"',
                allow_blank=True)
            sheet.add_data_validation(result)
            result.add(f"C{row}")

    sheet.freeze_panes = f"A{header_row + 1}"
    sheet.print_title_rows = f"{header_row}:{header_row}"
    sheet.print_area = f"A1:{LAST_COLUMN}{row}"
    sheet.page_setup.orientation = "landscape"
    sheet.page_setup.fitToWidth = 1
    sheet.page_setup.fitToHeight = 0
    sheet.sheet_properties.pageSetUpPr.fitToPage = True
    sheet.page_margins.left = sheet.page_margins.right = 0.25
    sheet.oddHeader.right.text = (
        f"{metadata['ENGDOC_DOCUMENT_ID']} Rev {metadata['ENGDOC_REVISION']}")
    sheet.oddFooter.center.text = f"{project} - {stage} Acceptance Record"
    sheet.oddFooter.right.text = "Page &P of &N"


def write_procedures(sheet, stage, procedures, metadata):
    """Write detailed procedure text; return {procedure ID: row}."""
    columns = [("ID", 18), ("Procedure", 30), ("Method", 18),
               ("Acceptance Criteria", 40), ("Procedure Detail", 90)]
    sheet.sheet_view.showGridLines = False
    for index, (_, width) in enumerate(columns, 1):
        sheet.column_dimensions[get_column_letter(index)].width = width
    title = sheet.cell(row=1, column=1,
                       value=f"{metadata['ENGDOC_PROJECT_NAME']} - DETAILED PROCEDURES".upper())
    title.font = Font(bold=True, size=16, color="FFFFFF")
    for index in range(1, len(columns) + 1):
        sheet.cell(row=1, column=index).fill = TITLE_FILL
    sheet.row_dimensions[1].height = 28
    for index, (header, _) in enumerate(columns, 1):
        cell = sheet.cell(row=3, column=index, value=header)
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = HEADER_FILL
        cell.border = BOX
        cell.alignment = Alignment(horizontal="center", vertical="center")
    rows = {}
    row = 3
    for procedure in procedures:
        if not procedure["description"]:
            continue
        row += 1
        rows[procedure["id"]] = row
        values = [stage_id(procedure["id"], stage), procedure["title"],
                  procedure["method"], procedure["criteria"],
                  procedure["description"]]
        for index, value in enumerate(values, 1):
            cell = sheet.cell(row=row, column=index, value=value)
            cell.border = BOX
            cell.alignment = WRAP_TOP
        sheet.row_dimensions[row].height = row_height(
            [(values[3], 40), (values[4], 90)])
    sheet.freeze_panes = "A4"
    sheet.print_title_rows = "3:3"
    sheet.page_setup.orientation = "landscape"
    sheet.page_setup.fitToWidth = 1
    sheet.page_setup.fitToHeight = 0
    sheet.sheet_properties.pageSetUpPr.fitToPage = True
    sheet.oddFooter.right.text = "Page &P of &N"
    return rows


def stage_outputs(procedures):
    """Return {stage: filename} for the checklists: fat.xlsx and sat.xlsx."""
    return {stage: f"{stage.lower()}.xlsx" for stage in STAGE_ORDER}


def export_stage_xlsx(stage, procedures, output, metadata, identification=None):
    """Export the blank STAGE checklist workbook for PROCEDURES to OUTPUT.

    The checklist sheet is modeled on a signed acceptance record: system
    identification, the checks grouped by section, and an overall
    disposition with signatures.  Procedures with body text are listed in
    full on a Procedures sheet, linked from their checklist IDs.
    """
    if identification is None:
        identification = [(label, "") for label in DEFAULT_IDENTIFICATION]
    selected = [item for item in procedures if stage in item["stages"]]
    workbook = Workbook()
    checklist = workbook.active
    checklist.title = "Checklist"
    linked = {}
    if any(item["description"] for item in selected):
        linked = write_procedures(workbook.create_sheet("Procedures"), stage,
                                  selected, metadata)
    write_checklist(checklist, stage, selected, identification, metadata, linked)

    apply_workbook_metadata(workbook, metadata)
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    workbook.save(output)


def export_checklists(procedures, output_directory, metadata, identification=None):
    """Write one checklist workbook per stage; return the paths written."""
    paths = []
    for stage, name in stage_outputs(procedures).items():
        path = Path(output_directory) / name
        export_stage_xlsx(stage, procedures, path, metadata, identification)
        paths.append(path)
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validate", action="store_true")
    parser.add_argument("input", type=Path)
    parser.add_argument("output_directory", type=Path, nargs="?",
                        help="directory receiving fat.xlsx, sat.xlsx, ...")
    args = parser.parse_args()
    if not args.validate and args.output_directory is None:
        parser.error("output_directory is required unless --validate is used")
    try:
        metadata, metadata_warnings = load_and_validate_metadata(args.input)
        procedures = parse_procedures(args.input)
        warnings = validate_procedures(procedures)
    except ValueError as exc:
        parser.exit(1, f"ERROR: {exc}\n")
    warnings = [f"metadata: {warning}" for warning in metadata_warnings] + warnings
    for warning in warnings:
        print(f"WARNING: {warning}")
    if args.validate:
        print(
            f"Validation passed: {len(procedures)} procedures, "
            f"{len(warnings)} warning(s)"
        )
    else:
        keywords = read_keywords(args.input)
        for key in ("ENGDOC_SUPPLIER", "ENGDOC_CUSTOMER"):
            metadata[key] = keywords.get(key, "").strip()
        paths = export_checklists(procedures, args.output_directory, metadata,
                                  read_identification(args.input))
        print(f"Exported {len(procedures)} procedures to "
              + ", ".join(path.name for path in paths))


if __name__ == "__main__":
    main()
